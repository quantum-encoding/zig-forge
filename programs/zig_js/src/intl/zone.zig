//! Time zones: the rules in force of the IANA database, UTC offsets, and what the host says
//! of local time. zones.txt is written by tools/gen_zones.py.
const std = @import("std");
const common = @import("common.zig");
const date = @import("../builtins/date.zig");
const Runtime = @import("../runtime.zig").Runtime;

const table = @embedFile("zones.txt");

pub const Zone = union(enum) {
    /// Offsets from the host. The database's name for it is asked of the host too.
    local,
    utc,
    /// Minutes.
    fixed: i16,
    /// Where its line begins in `table`.
    named: u32,

    /// Null: no such time zone.
    pub fn find(s: []const u8) ?Zone {
        if (s.len > 0 and (s[0] == '+' or s[0] == '-')) return if (offsetOf(s)) |m| .{ .fixed = m } else null;
        for ([_][]const u8{ "UTC", "Etc/UTC", "Etc/UCT", "Etc/GMT", "Etc/Universal", "Etc/Zulu", "Etc/Greenwich", "Etc/GMT0", "Etc/GMT+0", "Etc/GMT-0", "GMT", "UCT", "Universal", "Zulu", "Greenwich", "GMT0", "GMT+0", "GMT-0" }) |x|
            if (std.ascii.eqlIgnoreCase(s, x)) return .utc;
        // Halving by bytes: from any place, back to the beginning of its line.
        var lo: usize = 0;
        var hi: usize = table.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const from = if (std.mem.lastIndexOfScalar(u8, table[lo..mid], '\n')) |i| lo + i + 1 else lo;
            const n = nameAt(from);
            switch (std.ascii.orderIgnoreCase(s, n)) {
                .eq => return .{ .named = @intCast(from) },
                .lt => hi = from,
                .gt => lo = std.mem.indexOfScalarPos(u8, table, from, '\n').? + 1,
            }
        }
        return null;
    }

    pub fn name(z: Zone, rt: *Runtime, buf: *[64]u8) []const u8 {
        return switch (z) {
            .utc => "UTC",
            .named => |i| nameAt(i),
            .fixed => |m| std.fmt.bufPrint(buf, "{c}{d:0>2}:{d:0>2}", .{ @as(u8, if (m < 0) '-' else '+'), @abs(m) / 60, @abs(m) % 60 }) catch unreachable,
            .local => blk: {
                if (rt.host.tz_name) |f| if (find(f(rt.host.ctx))) |x| if (x != .local) break :blk x.name(rt, buf);
                if (rt.host.tz_offset == null) break :blk "UTC";
                const m: i16 = @intFromFloat(date.offset(rt, date.now(rt), false) / 60000);
                break :blk (Zone{ .fixed = m }).name(rt, buf);
            },
        };
    }

    /// The offset in milliseconds at `t`, and whether that is summer time.
    pub fn at(z: Zone, rt: *Runtime, t: f64) struct { f64, bool } {
        switch (z) {
            .utc => return .{ 0, false },
            .fixed => |m| return .{ @as(f64, @floatFromInt(m)) * 60000, false },
            .local => {
                const known: ?Zone = if (rt.host.tz_name) |f| find(f(rt.host.ctx)) else null;
                const o = date.offset(rt, t, false);
                return .{ o, if (known) |x| x == .named and x.at(rt, t)[1] else false };
            },
            .named => |i| {
                const r: Rule = .parse(ruleAt(i));
                const summer = r.summer(t);
                return .{ @as(f64, @floatFromInt(if (summer) r.dst else r.std_)) * 1000, summer };
            },
        }
    }

    /// The abbreviation in the database, such as CET, or null where it has none in letters.
    pub fn abbreviation(z: Zone, rt: *Runtime, summer: bool) ?[]const u8 {
        switch (z) {
            .utc => return "UTC",
            .fixed => return null,
            .local => {
                const f = rt.host.tz_name orelse return if (rt.host.tz_offset == null) "UTC" else null;
                const x = find(f(rt.host.ctx)) orelse return null;
                return if (x == .local) null else x.abbreviation(rt, summer);
            },
            .named => |i| {
                const r: Rule = .parse(ruleAt(i));
                const s = if (summer) r.dst_name else r.std_name;
                return if (s.len > 0 and std.ascii.isAlphabetic(s[0])) s else null;
            },
        }
    }
};

fn nameAt(i: usize) []const u8 {
    return table[i..std.mem.indexOfScalarPos(u8, table, i, ' ').?];
}

fn ruleAt(i: usize) []const u8 {
    const a = std.mem.indexOfScalarPos(u8, table, i, ' ').? + 1;
    return table[a..std.mem.indexOfScalarPos(u8, table, a, '\n').?];
}

/// `+01`, `+0100` or `+01:00`, in minutes.
fn offsetOf(s: []const u8) ?i16 {
    var d: [4]u8 = @splat('0');
    var n: usize = 0;
    for (s[1..], 1..) |c, i| {
        if (c == ':' and i == 3 and s.len == 6) continue;
        if (!std.ascii.isDigit(c) or n == 4) return null;
        d[n] = c;
        n += 1;
    }
    if (n != 2 and n != 4) return null;
    const h: i16 = (d[0] - '0') * 10 + (d[1] - '0');
    const m: i16 = (d[2] - '0') * 10 + (d[3] - '0');
    if (h > 23 or m > 59) return null;
    return if (s[0] == '-') -(h * 60 + m) else h * 60 + m;
}

/// All names, one per line of `table`.
pub fn names() std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, table[0 .. table.len - 1], '\n');
}

// POSIX TZ strings ------------------------------------------------------------------------

/// The rule of a zone, with offsets in seconds east of UTC.
const Rule = struct {
    std_name: []const u8 = "",
    dst_name: []const u8 = "",
    std_: i32 = 0,
    dst: i32 = 0,
    start: ?Change = null,
    end: Change = undefined,

    /// The `week`th `day` of `month` (5: the last), at `time` seconds after midnight.
    const Change = struct { month: u8, week: u8, day: u8, time: i32 };

    fn parse(s: []const u8) Rule {
        var p: Scan = .{ .s = s };
        var r: Rule = .{ .std_name = p.word() };
        r.std_ = -p.time();
        r.dst = r.std_;
        if (p.i == s.len) return r;
        r.dst_name = p.word();
        r.dst = if (p.i < s.len and s[p.i] != ',') -p.time() else r.std_ + 3600;
        r.start = p.change();
        r.end = p.change();
        return r;
    }

    fn summer(r: *const Rule, t: f64) bool {
        const start = r.start orelse return false;
        const y = date.fields(t + @as(f64, @floatFromInt(r.std_)) * 1000).year;
        const a = moment(start, y) - @as(f64, @floatFromInt(r.std_)) * 1000;
        const b = moment(r.end, y) - @as(f64, @floatFromInt(r.dst)) * 1000;
        return if (a < b) t >= a and t < b else t >= a or t < b;
    }

    fn moment(c: Change, year: f64) f64 {
        const m: f64 = @floatFromInt(c.month - 1);
        const first = date.days(year, m);
        const last = date.days(year + @floor((m + 1) / 12), @mod(m + 1, 12)) - 1;
        // 1 January 1970 was a Thursday.
        const skip = @mod(@as(f64, @floatFromInt(c.day)) - (first + 4), 7);
        var day = first + skip + 7 * @as(f64, @floatFromInt(c.week - 1));
        if (day > last) day -= 7;
        return day * 86400000 + @as(f64, @floatFromInt(c.time)) * 1000;
    }
};

const Scan = struct {
    s: []const u8,
    i: usize = 0,

    fn word(p: *Scan) []const u8 {
        const quoted = p.s[p.i] == '<';
        const a = p.i + @intFromBool(quoted);
        p.i = a;
        while (p.i < p.s.len and (if (quoted) p.s[p.i] != '>' else std.ascii.isAlphabetic(p.s[p.i]))) p.i += 1;
        defer p.i += @intFromBool(quoted);
        return p.s[a..p.i];
    }

    fn number(p: *Scan) i32 {
        var n: i32 = 0;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) : (p.i += 1) n = n * 10 + (p.s[p.i] - '0');
        return n;
    }

    fn eat(p: *Scan, c: u8) bool {
        if (p.i >= p.s.len or p.s[p.i] != c) return false;
        p.i += 1;
        return true;
    }

    /// Seconds.
    fn time(p: *Scan) i32 {
        const minus = p.eat('-');
        if (!minus) _ = p.eat('+');
        var n = p.number() * 3600;
        if (p.eat(':')) n += p.number() * 60;
        if (p.eat(':')) n += p.number();
        return if (minus) -n else n;
    }

    fn change(p: *Scan) Rule.Change {
        _ = p.eat(',');
        _ = p.eat('M');
        const month = p.number();
        _ = p.eat('.');
        const week = p.number();
        _ = p.eat('.');
        const day = p.number();
        return .{ .month = @intCast(month), .week = @intCast(week), .day = @intCast(day), .time = if (p.eat('/')) p.time() else 7200 };
    }
};

test "every line of the table is a rule, and every name is found" {
    var it = names();
    while (it.next()) |line| {
        const n = line[0..std.mem.indexOfScalar(u8, line, ' ').?];
        const z = Zone.find(n) orelse return error.TestUnexpectedResult;
        const r: Rule = .parse(line[n.len + 1 ..]);
        if (z == .named) try std.testing.expectEqualStrings(n, nameAt(z.named));
        try std.testing.expect(@abs(r.std_) <= 14 * 3600 and @abs(r.dst) <= 14 * 3600);
        if (r.start) |c| for ([_]Rule.Change{ c, r.end }) |x| {
            try std.testing.expect(x.month >= 1 and x.month <= 12 and x.week >= 1 and x.week <= 5 and x.day <= 6);
        };
    }
    try std.testing.expect(Zone.find("Europe/Atlantis") == null);
    try std.testing.expect(Zone.find("europe/paris").? == .named);
}

test "changes of the clock in 2026, as zdump of tzcode 2026f gives them" {
    // zone, the moment in seconds, the offset one second before and at it
    const rows = @import("zone_anchors.zig").rows;
    for (rows) |x| {
        const r: Rule = .parse(ruleAt(Zone.find(x[0]).?.named));
        const t: f64 = @floatFromInt(x[1]);
        try std.testing.expectEqual(x[2], if (r.summer(t * 1000 - 1000)) r.dst else r.std_);
        try std.testing.expectEqual(x[3], if (r.summer(t * 1000)) r.dst else r.std_);
    }
}
