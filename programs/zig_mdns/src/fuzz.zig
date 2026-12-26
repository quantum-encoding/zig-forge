//! Damaged and forged messages against a whole engine. Input lies right in front of a page that
//! cannot be read, output right in front of one that cannot be written.

const std = @import("std");
const mdns = @import("zig_mdns");
const Engine = mdns.Engine;
const posix = std.posix;
const page = 64 * 1024;

fn fenced() ![]u8 {
    const m = try posix.mmap(null, 2 * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (posix.errno(posix.system.mprotect(m.ptr + page, page, .{})) != .SUCCESS) return error.NoFence;
    return m[0 .. 2 * page];
}

const words = [_][]const u8{ "_http", "_tcp", "local", "box", "x", "_services", "_dns-sd", "_udp", "_sub", "_p", "box-2", "x (2)", "10", "2", "0", "192", "in-addr", "arpa", "\xff\x00", &@as([63]u8, @splat(97)) };
const types = [_]mdns.Type{ .A, .AAAA, .PTR, .SRV, .TXT, .NSEC, .ANY, .SOA, .MX, .OPT, .CNAME, .PX };

const Maker = struct {
    r: std.Random,
    out: []u8,
    n: usize = 0,
    starts: [64]u16 = undefined,
    count: usize = 0,

    fn put(m: *Maker, bytes: []const u8) void {
        const k = @min(bytes.len, m.out.len - m.n);
        @memcpy(m.out[m.n..][0..k], bytes[0..k]);
        m.n += k;
    }

    fn int(m: *Maker, comptime T: type, v: T) void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .big);
        m.put(&b);
    }

    fn label(m: *Maker, l: []const u8) void {
        if (m.count < m.starts.len) {
            m.starts[m.count] = @intCast(m.n);
            m.count += 1;
        }
        m.put(&.{@intCast(l.len)});
        m.put(l);
    }

    fn name(m: *Maker) void {
        const r = m.r;
        switch (r.uintLessThan(u8, 12)) {
            0, 1 => for ([_][]const u8{ "_http", "_tcp", "local" }) |l| m.label(l),
            2, 3 => for ([_][]const u8{ "x", "_http", "_tcp", "local" }) |l| m.label(l),
            4, 5 => for ([_][]const u8{ "box", "local" }) |l| m.label(l),
            6 => for ([_][]const u8{ "_services", "_dns-sd", "_udp", "local" }) |l| m.label(l),
            7, 8 => if (m.count != 0) return m.int(u16, 0xc000 | m.starts[r.uintLessThan(usize, m.count)]),
            9 => return m.int(u16, r.int(u16) | 0xc000),
            else => for (0..r.uintAtMost(usize, 5)) |_| m.label(words[r.uintLessThan(usize, words.len)]),
        }
        m.put(&.{0});
    }

    fn record(m: *Maker) void {
        const r = m.r;
        m.name();
        const t = types[r.uintLessThan(usize, types.len)];
        m.int(u16, @backingInt(t));
        m.int(u16, if (r.uintLessThan(u8, 20) == 0) r.int(u16) else if (r.boolean()) 1 else 0x8001);
        m.int(u32, switch (r.uintLessThan(u8, 6)) {
            0 => 0,
            1 => 1,
            2 => r.int(u32),
            3 => 60,
            else => 4500,
        });
        const at = m.n;
        m.int(u16, 0);
        switch (t) {
            .A => m.put(&.{ 192, 0, 2, if (r.boolean()) 10 else r.int(u8) }),
            .AAAA => m.put(&@as([16]u8, @splat(r.int(u8)))),
            .PTR, .CNAME => m.name(),
            .SRV => {
                m.put(&.{ 0, 0, 0, 0, 0, if (r.boolean()) 80 else 81 });
                m.name();
            },
            .NSEC => {
                m.name();
                m.put(&.{ 0, 4, 0x40, 0, 0, r.int(u8) });
            },
            .TXT => m.put(if (r.boolean()) "\x00" else "\x03a=b"),
            .SOA, .PX => {
                m.int(u16, r.int(u16) & 0x3f);
                m.name();
                m.name();
            },
            else => for (0..r.uintAtMost(usize, 40)) |_| m.put(&.{r.int(u8)}),
        }
        if (at + 2 <= m.out.len) std.mem.writeInt(u16, m.out[at..][0..2], @intCast(m.n - @min(m.n, at + 2)), .big);
    }

    /// Mostly well formed, about names the engine cares for.
    fn message(m: *Maker) usize {
        const r = m.r;
        var counts: [4]u16 = undefined;
        const response = r.boolean();
        const most: u16 = if (r.uintLessThan(u8, 50) == 0) 400 else 4;
        for (&counts, 0..) |*c, i| c.* = if (i == 0 and response) 0 else r.uintAtMost(u16, most);
        m.int(u16, r.int(u16));
        m.int(u16, if (response) 0x8400 else if (r.uintLessThan(u8, 4) == 0) 0x0200 else 0);
        for (counts) |c| m.int(u16, c);
        for (0..counts[0]) |_| {
            m.name();
            m.int(u16, @backingInt(types[r.uintLessThan(usize, types.len)]));
            m.int(u16, if (r.boolean()) 1 else 0x8001);
        }
        for (0..@as(usize, counts[1]) + counts[2] + counts[3]) |_| m.record();
        // Then damage.
        if (r.uintLessThan(u8, 3) == 0) for (0..r.uintAtMost(usize, 4)) |_| {
            m.out[r.uintLessThan(usize, m.n)] = r.int(u8);
        };
        if (r.uintLessThan(u8, 10) == 0) m.n = r.uintAtMost(usize, m.n);
        return m.n;
    }
};

/// Say which timer has passed without being served.
fn overdue(e: *const Engine, now: i64) void {
    const p = std.debug.print;
    p("host {t} {d}\n", .{ e.host.claim.state, e.host.claim.at - now });
    for (&e.host.mine, 0..) |*m, i| if (m.due <= now) p("host record {d}: {any}\n", .{ i, m.* });
    for (e.offered) |*o| if (o.used) {
        p("service {t} {d}\n", .{ o.claim.state, o.claim.at - now });
        for (&o.mine, 0..) |*m, i| if (m.due <= now) p("service record {d}: {any}\n", .{ i, m.* });
    };
    for (&e.replies) |*r| if (r.at <= now) p("reply {d}\n", .{r.at - now});
    for (e.asked) |*q| if (q.due() <= now) p("question {d}: users {d} next {d} refresh {}\n", .{ @backingInt(q.type), q.users, q.next -| now, q.refresh });
    for (e.cache.entries.items) |*c| if (!c.dead and (c.listed or c.expires <= now or (c.wanted and c.refresh_at <= now)))
        p("cached {d}: listed {} reported {} wanted {} expires {d} refresh {d}\n", .{ @backingInt(c.type), c.listed, c.reported, c.wanted, c.expires -| now, c.refresh_at -| now });
}

pub fn run(gpa: std.mem.Allocator, seed: u64, rounds: usize) !void {
    const in = try fenced();
    defer posix.munmap(@alignCast(in));
    const out = try fenced();
    defer posix.munmap(@alignCast(out));
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const payload = 600 + r.uintAtMost(usize, 900);
    var e = try Engine.init(gpa, r, .{
        .payload = payload,
        .cache = .{ .entries = 1 + r.uintAtMost(usize, 60), .bytes = 100 + r.uintAtMost(usize, 5000) },
        .unicast = r.boolean(),
    });
    defer e.deinit();
    var now: i64 = 0;
    try e.setHost(now, "box", &.{ .{ .address = .{ .ip4 = .{ 192, 0, 2, 10 } }, .prefix = 24 }, .{ .address = .{ .ip6 = @splat(9) }, .prefix = 64 } });
    var service: ?mdns.Owner = null;
    const http = try mdns.ServiceType.parse("_http._tcp");
    var questions: [4]?mdns.engine.QuestionId = @splat(null);
    const asked = [_]struct { []const u8, mdns.Type }{ .{ "_http._tcp.local", .PTR }, .{ "x._http._tcp.local", .ANY }, .{ "box.local", .AAAA }, .{ "x\\032(2)._http._tcp.local", .SRV } };
    var scratch: [9100]u8 = undefined;
    for (0..rounds) |_| {
        switch (r.uintLessThan(u8, 60)) {
            0 => if (service) |s| {
                e.withdraw(s);
                service = null;
            },
            1, 2 => if (service == null) {
                service = try e.offer(now, .{ .instance = "x", .type = http, .port = 80, .subtypes = &.{"_p"} });
            },
            3...6 => {
                const i = r.uintLessThan(usize, asked.len);
                if (questions[i]) |q| {
                    e.stop(q);
                    questions[i] = null;
                } else questions[i] = try e.ask(now, try mdns.name.parse(asked[i][0]), asked[i][1]);
            },
            7 => e.restart(now),
            8 => if (service) |s| try e.updateTxt(now, s, if (r.boolean()) "\x00" else "\x03a=b"),
            9 => try e.setHost(now, "box", &.{.{ .address = .{ .ip4 = .{ 192, 0, 2, 10 + r.uintLessThan(u8, 2) } }, .prefix = 24 }}),
            10 => e.reconfirm(now, (try http.name()).wireFormat(), .PTR),
            else => {},
        }
        var m: Maker = .{ .r = r, .out = &scratch };
        const n = m.message();
        const bytes = in[page - n .. page];
        @memcpy(bytes, scratch[0..n]);
        const source: mdns.Address = if (r.uintLessThan(u8, 8) == 0) .{ .ip6 = @splat(r.int(u8)) } else .{ .ip4 = .{ 192, 0, 2, r.int(u8) } };
        e.receive(now, .{
            .source = source,
            .source_port = if (r.uintLessThan(u8, 4) == 0) r.int(u16) else 5353,
            .multicast = r.uintLessThan(u8, 4) != 0,
            .hops = if (r.boolean()) 255 else null,
            .bytes = bytes,
        });
        var sent: usize = 0;
        while (e.poll(now, out[page - payload .. page])) |o| {
            sent += 1;
            if (sent > 500) return error.NeverStops;
            if (o.bytes.len > payload) return error.TooLong;
            // What it says has to be readable.
            _ = try mdns.Message.parse(o.bytes);
        }
        while (e.nextEvent(now)) |event| switch (event) {
            .added, .removed => |x| {
                var w: std.Io.Writer = .fixed(&scratch);
                try mdns.name.print(&w, x.name);
            },
            else => {},
        };
        if (e.cache.used > e.options.cache.bytes or e.cache.entries.items.len > e.options.cache.entries) return error.OverLimit;
        var used: usize = 0;
        for (e.cache.entries.items) |c| used += c.bytes.len;
        if (used != e.cache.used) return error.Miscounted;
        var counted: usize = 0;
        for (e.cache.sources) |s| counted += s.count;
        if (counted != e.cache.entries.items.len) return error.Miscounted;
        // Having done all there was to do, it must not want to be called again at once.
        if (e.nextWake()) |t| {
            if (t <= now) {
                overdue(&e, now);
                return error.NeverSleeps;
            }
            if (r.uintLessThan(u8, 3) == 0) now = t;
        }
        now += r.intRangeAtMost(i64, 0, if (r.uintLessThan(u8, 30) == 0) 1_000_000 else 40);
    }
}

fn milliseconds() f64 {
    var t: posix.timespec = undefined;
    _ = posix.system.clock_gettime(.MONOTONIC, &t);
    return @as(f64, @floatFromInt(t.sec)) * 1000 + @as(f64, @floatFromInt(t.nsec)) / 1e6;
}

/// One engine among hosts that send without pause and may give any source address: how much it
/// can be made to send, and to whom.
fn flood(gpa: std.mem.Allocator, seed: u64) !struct { most_multicast: usize, most_unicast: usize } {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var e = try Engine.init(gpa, r, .{});
    defer e.deinit();
    var now: i64 = 0;
    try e.setHost(now, "box", &.{ .{ .address = .{ .ip4 = .{ 192, 0, 2, 10 } }, .prefix = 24 }, .{ .address = .{ .ip6 = .{ 0xfe, 0x80 } ++ @as([13]u8, @splat(0)) ++ .{9} }, .prefix = 64 } });
    const http = try mdns.ServiceType.parse("_http._tcp");
    for ([_][]const u8{ "x", "x (2)", "10", "2" }) |l| _ = try e.offer(now, .{ .instance = l, .type = http, .port = 80, .subtypes = &.{"_p"} });
    _ = try e.ask(now, try http.name(), .PTR);
    var out: [1452]u8 = undefined;
    // Bytes and packets in each second.
    var second: i64 = 0;
    var multicast: usize = 0;
    var unicast: usize = 0;
    var most_multicast: usize = 0;
    var most_unicast: usize = 0;
    var scratch: [9100]u8 = undefined;
    while (now < 120_000) {
        var m: Maker = .{ .r = r, .out = &scratch };
        const n = m.message();
        const near = r.uintLessThan(u8, 4) != 0;
        const source: mdns.Address = if (r.uintLessThan(u8, 4) == 0) .{ .ip6 = .{ @as(u8, if (near) 0xfe else 0x20), 0x80 } ++ @as([13]u8, @splat(0)) ++ .{r.int(u8)} } else .{ .ip4 = .{ @as(u8, if (near) 192 else 198), 0, 2, r.int(u8) } };
        e.receive(now, .{
            .source = source,
            .source_port = if (r.boolean()) r.int(u16) else 5353,
            .multicast = r.boolean(),
            .hops = 255,
            .bytes = scratch[0..n],
        });
        while (e.poll(now, &out)) |o| {
            if (o.to) |to| {
                unicast += 1;
                const on_link = switch (to.address) {
                    .ip4 => |b| b[0] == 192 and b[3] != 255,
                    .ip6 => |b| b[0] == 0xfe,
                };
                if (!on_link or to.port == 0) return error.SentElsewhere;
            } else multicast += o.bytes.len;
        }
        while (e.nextEvent(now)) |_| {}
        now += r.intRangeAtMost(i64, 0, 2);
        if (@divFloor(now, 1000) != second) {
            second = @divFloor(now, 1000);
            most_multicast = @max(most_multicast, multicast);
            most_unicast = @max(most_unicast, unicast);
            multicast = 0;
            unicast = 0;
        }
    }
    // Twenty a second after a burst of twenty.
    if (most_unicast > 41) return error.TooManyAnswers;
    return .{ .most_multicast = most_multicast, .most_unicast = most_unicast };
}

/// How long messages of the largest size take that are made to be expensive.
fn costs(gpa: std.mem.Allocator) !void {
    var prng: std.Random.DefaultPrng = .init(1);
    var out: [1452]u8 = undefined;
    for ([_]usize{ 64, 512 }) |services| for ([_]enum { types, any, probe, answers, unknown }{ .types, .any, .probe, .answers, .unknown }) |kind| {
        var e = try Engine.init(gpa, prng.random(), .{ .services = services });
        defer e.deinit();
        try e.setHost(0, "box", &.{.{ .address = .{ .ip4 = .{ 192, 0, 2, 10 } }, .prefix = 24 }});
        const http = try mdns.ServiceType.parse("_http._tcp");
        for (0..services) |i| {
            var l: [20]u8 = undefined;
            _ = try e.offer(0, .{ .instance = try std.fmt.bufPrint(&l, "s{d}", .{i}), .type = http, .port = 80 });
        }
        _ = try e.ask(0, try http.name(), .PTR);
        var now: i64 = 0;
        const until: i64 = if (kind == .probe) 600 else 20_000;
        while (now < until) : (now += 5) while (e.poll(now, &out)) |_| {};
        var m: [mdns.message.max_message]u8 = undefined;
        var n: usize = 12;
        var questions: u16 = 0;
        var records: u16 = 0;
        const first: []const u8 = switch (kind) {
            .types => mdns.name.service_types,
            .probe => "\x03box\x05local\x00",
            else => "\x05_http\x04_tcp\x05local\x00",
        };
        const share: usize = switch (kind) {
            .types, .any => m.len,
            .probe => m.len / 2,
            .answers, .unknown => 40,
        };
        while (n + first.len + 6 <= share) : (questions += 1) {
            const name = if (questions == 0) first else "\xc0\x0c";
            @memcpy(m[n..][0..name.len], name);
            @memcpy(m[n + name.len ..][0..4], "\x00\xff\x00\x01");
            if (kind == .any or kind == .types) std.mem.writeInt(u16, m[n + name.len ..][0..2], if (questions % 2 == 0) 12 else questions, .big);
            n += name.len + 4;
        }
        if (questions == 0) return error.NoQuestion;
        if (share != m.len) while (n + 20 <= m.len) : (records += 1) {
            @memcpy(m[n..][0..2], "\xc0\x0c");
            const probe = kind == .probe;
            @memcpy(m[n + 2 ..][0..10], if (probe) "\x00\x01\x00\x01\x00\x00\x00\x78\x00\x04" else "\x00\x0c\x00\x01\x00\x00\x11\x94\x00\x05");
            if (probe) {
                std.mem.writeInt(u32, m[n + 12 ..][0..4], records, .big);
                n += 16;
            } else {
                m[n + 12 ..][0..5].* = .{ 2, @truncate(records >> 8), @truncate(records), 0xc0, 0x0c };
                n += 17;
            }
        };
        @memset(m[0..12], 0);
        if (kind == .answers) {
            m[2] = 0x84;
        }
        std.mem.writeInt(u16, m[4..6], questions, .big);
        std.mem.writeInt(u16, m[if (kind == .probe) 8 else 6..][0..2], records, .big);
        const before = milliseconds();
        for (0..20) |_| e.receive(now, .{ .source = .{ .ip4 = .{ 192, 0, 2, 7 } }, .source_port = 5353, .multicast = true, .hops = 255, .bytes = m[0..n] });
        if (e.stats.malformed != 0) return error.Malformed;
        std.debug.print("{d} services, {t}: {d} questions, {d} records, {d:.2} ms\n", .{ services, kind, questions, records, (milliseconds() - before) / 20 });
    };
}

/// The same for many records about our own names, as known answers and in responses.
fn recordCosts(gpa: std.mem.Allocator) !void {
    var prng: std.Random.DefaultPrng = .init(1);
    var out: [1452]u8 = undefined;
    for ([_]usize{ 64, 512 }) |services| for ([_][]const u8{ mdns.name.service_types, "\x05_t000\x04_tcp\x05local\x00" }) |own| for ([_]bool{ false, true }) |many_types| for ([_]bool{ false, true }) |response| {
        var e = try Engine.init(gpa, prng.random(), .{ .services = services });
        defer e.deinit();
        try e.setHost(0, "box", &.{.{ .address = .{ .ip4 = .{ 192, 0, 2, 10 } }, .prefix = 24 }});
        for (0..services) |i| {
            var l: [20]u8 = undefined;
            var t: [20]u8 = undefined;
            const kind = try std.fmt.bufPrint(&t, "_t{d:0>3}._tcp", .{if (many_types) i else 0});
            _ = try e.offer(0, .{ .instance = try std.fmt.bufPrint(&l, "s{d}", .{i}), .type = try .parse(kind), .port = 80 });
        }
        var now: i64 = 0;
        while (now < 20_000) : (now += 5) while (e.poll(now, &out)) |_| {};
        var m: [mdns.message.max_message]u8 = @splat(0);
        var n: usize = 12;
        var records: u16 = 0;
        while (n + own.len + 25 <= m.len) : (records += 1) {
            const name = if (records == 0) own else "\xc0\x0c";
            @memcpy(m[n..][0..name.len], name);
            n += name.len;
            // The last service's record, so that all are looked at.
            const data: []const u8 = if (records != 0) &.{ 0xc0, 12 + 0 } else if (own.ptr == mdns.name.service_types.ptr) "\x05_t511\x04_tcp\x05local\x00" else "\x04s511\xc0\x0c";
            @memcpy(m[n..][0..8], "\x00\x0c\x00\x01\x00\x00\x11\x94");
            std.mem.writeInt(u16, m[n + 8 ..][0..2], @intCast(data.len), .big);
            @memcpy(m[n + 10 ..][0..data.len], data);
            if (records != 0) std.mem.writeInt(u16, m[n + 10 ..][0..2], 0xc000 | @as(u16, @intCast(12 + own.len + 10)), .big);
            n += 10 + data.len;
        }
        std.mem.writeInt(u16, m[6..8], records, .big);
        if (response) m[2] = 0x84;
        const before = milliseconds();
        for (0..5) |_| e.receive(now, .{ .source = .{ .ip4 = .{ 192, 0, 2, 7 } }, .source_port = 5353, .multicast = true, .hops = 255, .bytes = m[0..n] });
        if (e.stats.malformed != 0) return error.Malformed;
        std.debug.print("{d} services, {s}, {s} types, {s}: {d} records, {d:.2} ms\n", .{ services, if (response) "response" else "known", if (many_types) "many" else "one", if (own.ptr == mdns.name.service_types.ptr) "types" else "instances", records, (milliseconds() - before) / 5 });
    };
}

/// fuzz SEEDS FIRST_SEED: that many engines, 20000 messages each. fuzz cost: expensive messages.
/// fuzz flood FIRST_SEED SEEDS: what others can make an engine send.
pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const what = args.next() orelse "10";
    if (std.mem.eql(u8, what, "cost")) {
        try costs(init.gpa);
        return recordCosts(init.gpa);
    }
    if (std.mem.eql(u8, what, "flood")) {
        const from = try std.fmt.parseInt(u64, args.next() orelse "1", 10);
        const count = try std.fmt.parseInt(u64, args.next() orelse "20", 10);
        var bytes: usize = 0;
        var packets: usize = 0;
        for (from..from + count) |seed| {
            const got = flood(init.gpa, seed) catch |e| {
                std.debug.print("flood, seed {d}: {t}\n", .{ seed, e });
                return e;
            };
            bytes = @max(bytes, got.most_multicast);
            packets = @max(packets, got.most_unicast);
        }
        std.debug.print("{d} floods of two minutes from seed {d}: at most {d} bytes multicast and {d} unicast answers in a second\n", .{ count, from, bytes, packets });
        return;
    }
    const seeds = try std.fmt.parseInt(u64, what, 10);
    const first = try std.fmt.parseInt(u64, args.next() orelse "1", 10);
    for (first..first + seeds) |seed| run(init.gpa, seed, 20_000) catch |e| {
        std.debug.print("seed {d}: {t}\n", .{ seed, e });
        return e;
    };
    std.debug.print("{d} seeds from {d}, 20000 messages each: clean\n", .{ seeds, first });
}
