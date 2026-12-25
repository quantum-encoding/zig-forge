//! Rules of a zfirewall table that can never decide about a packet, because earlier ones
//! have taken all that they match. zfirewall warns when one earlier rule covers a later one
//! whole (`Table.covers`); here also several earlier rules together, and lists with "!", count.
//!
//!     shadowed RULES
//!
//! A rule that can decide comes with a packet for which it does, tried on zfirewall's own
//! `match`; one that cannot comes with the rules that take its packets, from a proof that
//! was checked.

const std = @import("std");
const sat = @import("sat");
const fw = @import("zfirewall");
const Lit = sat.Lit;
const Table = fw.Table;
const Rule = fw.table.Rule;
const Subject = fw.table.Subject;

pub const Finding = union(enum) {
    /// It decides about this packet.
    reachable: Subject,
    /// These earlier rules together take everything it matches; when there are none, no
    /// packet at all matches it.
    shadowed: []const u16,
};

/// The bits of a packet as far as rules can ask about them, most significant first.
const Packet = struct {
    out: Lit,
    v6: Lit,
    protocol: [8]Lit,
    icmp_type: [8]Lit,
    sport: [16]Lit,
    dport: [16]Lit,
    src: [128]Lit,
    dst: [128]Lit,
    /// One for each interface that is named anywhere; all false is another one.
    ifaces: []Lit,
};

const Encoder = struct {
    arena: std.mem.Allocator,
    s: *sat.Solver,
    table: *const Table,
    names: []const fw.Iface,
    p: Packet,
    yes: Lit,

    fn init(arena: std.mem.Allocator, s: *sat.Solver, table: *const Table) !Encoder {
        var names: std.ArrayList(fw.Iface) = .empty;
        try names.appendSlice(arena, table.skipSlice());
        for (table.ruleSlice()) |r|
            if (!r.iface.isAny() and !contains(names.items, r.iface)) try names.append(arena, r.iface);
        var p: Packet = undefined;
        inline for (.{ "out", "v6" }) |f| @field(p, f) = .pos(try s.newVar());
        inline for (.{ "protocol", "icmp_type", "sport", "dport", "src", "dst" }) |f| for (&@field(p, f)) |*l| {
            l.* = .pos(try s.newVar());
        };
        p.ifaces = try arena.alloc(Lit, names.items.len);
        for (p.ifaces) |*l| l.* = .pos(try s.newVar());
        const yes: Lit = .pos(try s.newVar());
        try s.addClause(&.{yes});
        try sat.cardinality.atMost(s, arena, p.ifaces, 1);
        // Rules see nothing of an interface that is skipped.
        for (p.ifaces[0..table.n_skips]) |l| try s.addClause(&.{l.not()});
        const e: Encoder = .{ .arena = arena, .s = s, .table = table, .names = names.items, .p = p, .yes = yes };
        // What the rules ever get to see: ICMP belongs to IPv4 and ICMPv6 to IPv6, and an
        // IPv4 address has 32 bits. Other protocols have no message type, which is 0 here.
        const icmp = try e.number(&p.protocol, fw.types.proto.icmp, 8);
        const icmpv6 = try e.number(&p.protocol, fw.types.proto.icmpv6, 8);
        try s.addClause(&.{ icmp.not(), p.v6.not() });
        try s.addClause(&.{ icmpv6.not(), p.v6 });
        for (p.icmp_type) |b| try s.addClause(&.{ b.not(), icmp, icmpv6 });
        inline for (.{ "src", "dst" }) |f| for (@field(p, f)[32..]) |b| try s.addClause(&.{ b.not(), p.v6 });
        return e;
    }

    /// A literal that is true exactly when all of `lits` are.
    fn all(e: Encoder, lits: []const Lit) !Lit {
        if (lits.len == 0) return e.yes;
        if (lits.len == 1) return lits[0];
        const o: Lit = .pos(try e.s.newVar());
        const long = try e.arena.alloc(Lit, lits.len + 1);
        for (long[0..lits.len], lits) |*x, l| {
            try e.s.addClause(&.{ o.not(), l });
            x.* = l.not();
        }
        long[lits.len] = o;
        try e.s.addClause(long);
        return o;
    }

    fn any(e: Encoder, lits: []const Lit) !Lit {
        const turned = try e.arena.alloc(Lit, lits.len);
        for (turned, lits) |*x, l| x.* = l.not();
        return (try e.all(turned)).not();
    }

    /// Whether the first `len` bits are those of `n`.
    fn number(e: Encoder, bits: []const Lit, n: u128, len: usize) !Lit {
        const same = try e.arena.alloc(Lit, len);
        for (same, bits[0..len], 0..) |*x, b, i| x.* = if (n >> @intCast(bits.len - 1 - i) & 1 != 0) b else b.not();
        return e.all(same);
    }

    /// Whether the port is at least `n`.
    fn atLeast(e: Encoder, bits: []const Lit, n: u16) !Lit {
        var o = e.yes;
        for (0..16) |i| {
            const b = bits[15 - i];
            o = if (n >> @intCast(i) & 1 != 0) try e.all(&.{ b, o }) else try e.any(&.{ b, o });
        }
        return o;
    }

    fn address(e: Encoder, span: fw.table.Span, bits: *const [128]Lit) !Lit {
        if (span.len == 0) return e.yes;
        var each: std.ArrayList(Lit) = .empty;
        for (e.table.prefixesOf(span)) |p| {
            const family = if (p.addr.family == .v6) e.p.v6 else e.p.v6.not();
            try each.append(e.arena, try e.all(&.{ family, try e.number(bits, p.addr.int(), p.len) }));
        }
        const in = try e.any(each.items);
        return if (span.negated) in.not() else in;
    }

    fn port(e: Encoder, span: fw.table.Span, bits: *const [16]Lit) !Lit {
        if (span.len == 0) return e.yes;
        var each: std.ArrayList(Lit) = .empty;
        for (e.table.portsOf(span)) |p| {
            const above = if (p.last == std.math.maxInt(u16)) e.yes.not() else try e.atLeast(bits, p.last + 1);
            try each.append(e.arena, try e.all(&.{ try e.atLeast(bits, p.first), above.not() }));
        }
        const in = try e.any(each.items);
        return if (span.negated) in.not() else in;
    }

    /// The conditions of `Table.match`, one by one.
    fn matches(e: Encoder, r: *const Rule) !Lit {
        var must: std.ArrayList(Lit) = .empty;
        try must.append(e.arena, if (r.direction == .out) e.p.out else e.p.out.not());
        for (e.names, e.p.ifaces) |n, l| if (r.iface.eql(n)) try must.append(e.arena, l);
        if (r.family) |f| try must.append(e.arena, if (f == .v6) e.p.v6 else e.p.v6.not());
        if (r.protocol) |p| try must.append(e.arena, try e.number(&e.p.protocol, p, 8));
        if (r.icmp_type) |t| {
            // Matches no packet that has no message type.
            const either = try e.any(&.{ try e.number(&e.p.protocol, fw.types.proto.icmp, 8), try e.number(&e.p.protocol, fw.types.proto.icmpv6, 8) });
            try must.appendSlice(e.arena, &.{ either, try e.number(&e.p.icmp_type, t, 8) });
        }
        try must.append(e.arena, try e.address(r.src, &e.p.src));
        try must.append(e.arena, try e.port(r.sport, &e.p.sport));
        try must.append(e.arena, try e.address(r.dst, &e.p.dst));
        try must.append(e.arena, try e.port(r.dport, &e.p.dport));
        return e.all(must.items);
    }

    fn unnamed(e: Encoder) !fw.Iface {
        var n: usize = 0;
        while (true) : (n += 1) {
            var text: [15]u8 = undefined;
            const i = fw.Iface.init(try std.fmt.bufPrint(&text, "other{d}", .{n})).?;
            if (!contains(e.names, i)) return i;
        }
    }

    fn read(e: Encoder, bits: []const Lit) u128 {
        var n: u128 = 0;
        for (bits) |b| n = n << 1 | @intFromBool(e.s.value(b));
        return n;
    }

    fn packet(e: Encoder) !Subject {
        const protocol: u8 = @intCast(e.read(&e.p.protocol));
        const icmp = protocol == fw.types.proto.icmp or protocol == fw.types.proto.icmpv6;
        var x: Subject = .{
            .direction = if (e.s.value(e.p.out)) .out else .in,
            .iface = try e.unnamed(),
            .src = undefined,
            .dst = undefined,
            .protocol = protocol,
            .sport = @intCast(e.read(&e.p.sport)),
            .dport = @intCast(e.read(&e.p.dport)),
            .icmp_type = if (icmp) @intCast(e.read(&e.p.icmp_type)) else null,
        };
        for (e.names, e.p.ifaces) |n, l| if (e.s.value(l)) {
            x.iface = n;
        };
        inline for (.{ "src", "dst" }) |f| {
            @field(x, f) = .{ .family = if (e.s.value(e.p.v6)) .v6 else .v4, .bytes = undefined };
            std.mem.writeInt(u128, &@field(x, f).bytes, e.read(&@field(e.p, f)), .big);
        }
        return x;
    }
};

fn contains(names: []const fw.Iface, i: fw.Iface) bool {
    for (names) |n| if (n.eql(i)) return true;
    return false;
}

fn compileText(gpa: std.mem.Allocator, text: []const u8) !*Table {
    const table = try gpa.create(Table);
    errdefer gpa.destroy(table);
    const report = try gpa.create(fw.Report);
    defer gpa.destroy(report);
    fw.compile(text, table, report) catch |e| {
        std.debug.print("line {d}, column {d}: {s}\n", .{ report.line, report.column, if (report.problem) |p| @tagName(p) else "?" });
        return e;
    };
    return table;
}

/// One finding for each rule of a valid table.
pub fn analyse(arena: std.mem.Allocator, table: *const Table) ![]const Finding {
    if (!table.valid()) return error.InvalidTable;
    var checker: sat.Checker = .init(arena);
    defer checker.deinit();
    var s: sat.Solver = .init(arena, .{ .proof = checker.sink() });
    defer s.deinit();
    const e: Encoder = try .init(arena, &s, table);
    const rules = table.ruleSlice();
    const matched = try arena.alloc(Lit, rules.len);
    const findings = try arena.alloc(Finding, rules.len);
    for (rules, matched, findings, 0..) |*r, *m, *f, i| {
        m.* = try e.matches(r);
        var assumed: std.ArrayList(Lit) = .empty;
        try assumed.append(arena, m.*);
        // One with a rate limit lets packets through to the next when it is used up.
        for (rules[0..i], matched[0..i]) |*q, l| if (q.limit == null) try assumed.append(arena, l.not());
        if (try s.solve(assumed.items, .{}) == .sat) {
            const x = try e.packet();
            // The packet has to do on the real thing what the model says.
            if (table.match(r, &x) != null) return error.WrongEncoding;
            for (rules[0..i]) |*q| if (q.limit == null and table.match(q, &x) == null) return error.WrongEncoding;
            f.* = .{ .reachable = x };
            continue;
        }
        var core: std.ArrayList(Lit) = .empty;
        try core.appendSlice(arena, s.core());
        _ = try sat.cores.shrink(arena, &s, &core, .{});
        if (!checker.refutes(s.coreId(), s.core())) return error.Unproved;
        var by: std.ArrayList(u16) = .empty;
        for (matched[0..i], 0..) |l, j| {
            const blamed = for (core.items) |c| {
                if (c == l.not()) break true;
            } else false;
            if (blamed and rules[j].limit == null and rules[j].direction == r.direction) try by.append(arena, @intCast(j));
        }
        f.* = .{ .shadowed = by.items };
    }
    return findings;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: shadowed RULES\n", .{});
        std.process.exit(1);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 20));
    const table = try compileText(arena, text);
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const w = &out.interface;
    var n: usize = 0;
    for (try analyse(arena, table), table.ruleSlice()) |f, r| switch (f) {
        .reachable => {},
        .shadowed => |by| {
            n += 1;
            try w.print("line {d}: ", .{r.line});
            if (by.len == 0) try w.writeAll("no packet can match this rule") else {
                try w.writeAll("never decides: everything it matches is taken by line");
                if (by.len > 1) try w.writeByte('s');
                for (by, 0..) |j, k| try w.print("{s} {d}", .{ if (k == 0) "" else ",", table.rules[j].line });
            }
            try w.writeByte('\n');
        },
    };
    try w.print("{d} rules, {d} of them never decide\n", .{ table.n_rules, n });
    try w.flush();
}

test "rules that others take together" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table = try compileText(arena,
        \\skip on lo
        \\default in drop
        \\default out accept
        \\accept in ipv4 tcp from 10.0.0.0/9 to port 22
        \\accept in ipv4 tcp from 10.128.0.0/9 to port 22
        \\accept in ipv4 tcp from 10.0.0.0/8 to port 22
        \\accept in tcp from 10.0.0.0/8 to port 20-22
        \\accept in udp to port 1000-1999 limit 10/minute
        \\accept in udp to port 1000-1999
        \\drop in on lo tcp
        \\
    );
    const f = try analyse(arena, table);
    const want = [_]?[]const u16{ null, null, &.{ 0, 1 }, null, null, null, &.{} };
    for (want, f) |x, y| if (x) |by| try std.testing.expectEqualSlices(u16, by, y.shadowed) else try std.testing.expect(y == .reachable);
    // zfirewall's own warning sees one rule at a time.
    var work: u32 = 1000;
    for (0..2) |j| try std.testing.expect(!table.covers(&table.rules[j], &table.rules[2], &work));
    try std.testing.expect(f[3].reachable.dport < 22);
}

const addresses = [_][]const u8{ "10.0.0.0/8", "10.0.0.0/9", "10.128.0.0/9", "10.128.0.1", "192.0.2.0/24", "2001:db8::/32", "2001:db8:8000::/33", "2001:db8::/33" };
const ports = [_][]const u8{ "22", "20-25", "80", "0-79", "80-65535", "443", "26-1023" };

/// A table of random rules made of a few pieces, so that they get in each other's way.
fn randomTable(arena: std.mem.Allocator, r: std.Random) !*Table {
    var w: std.Io.Writer.Allocating = .init(arena);
    const o = &w.writer;
    for (0..r.intRangeAtMost(usize, 2, 9)) |_| {
        try o.print("{s} {s}", .{ if (r.boolean()) "accept" else "drop", if (r.uintLessThan(u8, 4) == 0) "out" else "in" });
        if (r.uintLessThan(u8, 5) == 0) try o.print(" on eth{d}", .{r.uintLessThan(u8, 2)});
        const what = r.uintLessThan(u8, 6);
        if (what == 0) {
            try o.writeAll(" icmp type echo-request\n");
            continue;
        }
        if (what < 5) try o.writeAll(if (what < 3) " tcp" else " udp");
        // One rule is about one family.
        const family: []const []const u8 = if (r.boolean()) addresses[0..5] else addresses[5..];
        const sides = [_][]const u8{ " from", " to" };
        for (sides, 0..) |side, i| {
            const address = r.uintLessThan(u8, 3) == 0;
            const port = what < 5 and i == 1 and r.uintLessThan(u8, 3) != 0;
            if (address or port) try o.writeAll(side);
            if (address) try list(o, r, family);
            if (port) {
                try o.writeAll(" port");
                try list(o, r, &ports);
            }
        }
        try o.writeByte('\n');
    }
    return compileText(arena, w.written());
}

fn list(o: *std.Io.Writer, r: std.Random, from: []const []const u8) !void {
    try o.writeAll(if (r.uintLessThan(u8, 4) == 0) " !" else " ");
    try o.writeAll("{");
    const n = r.intRangeAtMost(usize, 1, 3);
    for (0..n) |i| try o.print("{s} {s}", .{ if (i == 0) "" else ",", from[r.uintLessThan(usize, from.len)] });
    try o.writeAll(" }");
}

test "random tables against packets from both sides of every border" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var shadowed: usize = 0;
    var warned: usize = 0;
    for (0..120) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        const table = try randomTable(arena, prng.random());
        const rules = table.ruleSlice();
        const findings = try analyse(arena, table);

        // Rules only change their mind at the borders of their ranges, so one packet from
        // each piece stands for all of it.
        var points: [2]std.ArrayList(fw.Addr) = @splat(.empty);
        for (&points) |*p| try p.appendSlice(arena, &.{ .v4(.{ 1, 1, 1, 1 }), .v6(@splat(0x30)) });
        var numbers: std.ArrayList(u16) = .empty;
        try numbers.append(arena, 0);
        for (rules) |*r| {
            for ([_]fw.table.Span{ r.src, r.dst }, &points) |span, *p| for (table.prefixesOf(span)) |x| {
                try addPoint(arena, p, x.addr);
                const after = x.addr.int() +% (@as(u128, 1) << @intCast(128 - @as(u32, x.len)));
                var a = x.addr;
                std.mem.writeInt(u128, &a.bytes, after, .big);
                try addPoint(arena, p, a);
            };
            for (table.portsOf(r.dport)) |x| for ([_]u16{ x.first, x.last +| 1 }) |n|
                if (std.mem.indexOfScalar(u16, numbers.items, n) == null) try numbers.append(arena, n);
        }
        var hit: [9]bool = @splat(false);
        for ([_]fw.Direction{ .in, .out }) |direction| for ([_][]const u8{ "eth0", "eth1", "eth9" }) |iface|
            for ([_]u8{ 1, 6, 17, 58, 200 }) |protocol| for ([_]u8{ 0, 8 }) |icmp_type|
                for (points[0].items) |src| for (points[1].items) |dst| for (numbers.items) |dport| {
                    const icmp = protocol == 1 or protocol == 58;
                    if (src.family != dst.family or (!icmp and icmp_type != 0)) continue;
                    if (icmp and (protocol == 58) != (src.family == .v6)) continue;
                    const x: Subject = .{ .direction = direction, .iface = fw.Iface.init(iface).?, .src = src, .dst = dst, .protocol = protocol, .sport = 0, .dport = dport, .icmp_type = if (icmp) icmp_type else null };
                    for (rules, 0..) |*r, i| if (table.match(r, &x) == null) {
                        hit[i] = true;
                        break;
                    };
                };
        for (findings, 0..) |f, i| {
            try std.testing.expectEqual(hit[i], f == .reachable);
            var work: u32 = 100_000;
            const covered = for (rules[0..i]) |*q| {
                if (table.covers(q, &rules[i], &work)) break true;
            } else false;
            if (covered) try std.testing.expect(f == .shadowed);
            if (f == .shadowed) shadowed += 1;
            if (covered) warned += 1;
        }
    }
    // Some are only seen here.
    try std.testing.expect(warned > 20 and shadowed > warned);
}

fn addPoint(arena: std.mem.Allocator, to: *std.ArrayList(fw.Addr), a: fw.Addr) !void {
    for (to.items) |x| if (x.eql(a)) return;
    try to.append(arena, a);
}
