//! The last two minutes, worked out from one sample after the other.

const std = @import("std");
const proc = @import("proc.zig");
const sample = @import("sample.zig");
const Track = @import("track.zig").Track;
const Sample = sample.Sample;

pub const Cpu = struct {
    /// Percent.
    busy: Track = .{},
    lock_wait: Track = .{},
    kilohertz: ?u64 = null,
    celsius: ?u64 = null,
    queue: ?u64 = null,
};

pub const Device = struct {
    name_buf: [32]u8 = undefined,
    name_len: usize = 0,
    /// Bytes in a second: read or received, and written or sent.
    in: Track = .{},
    out: Track = .{},
    /// Of those, in a second.
    ins: ?f32 = null,
    outs: ?f32 = null,
    /// Percent of the time.
    busy: ?f32 = null,
    /// Since boot.
    errors: u64 = 0,
    dropped: u64 = 0,
    /// Of a disk that says how it is.
    celsius: ?u64 = null,
    worn: ?u64 = null,
    failures: ?u64 = null,
    seen: bool = false,

    pub fn name(d: *const Device) []const u8 {
        return d.name_buf[0..d.name_len];
    }
    /// A disk's own word on itself, after what else is said of it; nothing if it has none.
    pub fn writeHealth(d: *const Device, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (d.celsius) |v| try w.print("   {d} \u{b0}C", .{v});
        if (d.worn) |v| try w.print("   {d} % worn", .{v});
        if (d.failures) |v| if (v > 0) try w.print("   {d} {s}", .{ v, if (v == 1) "error" else "errors" });
    }
    fn is(d: *const Device, n: []const u8) bool {
        return std.mem.eql(u8, d.name(), n[0..@min(n.len, d.name_buf.len)]);
    }
};

const Devices = struct {
    all: [sample.most_devices]Device = undefined,
    len: usize = 0,
    in: Track = .{},
    out: Track = .{},
    /// Whether this system says anything of them.
    known: bool = false,

    fn get(d: *Devices, name: []const u8) ?*Device {
        for (d.all[0..d.len]) |*x| if (x.is(name)) return x;
        if (d.len == d.all.len) return null;
        const x = &d.all[d.len];
        d.len += 1;
        x.* = .{ .name_len = @min(name.len, x.name_buf.len) };
        @memcpy(x.name_buf[0..x.name_len], name[0..x.name_len]);
        return x;
    }
    /// One that was pulled out is gone.
    fn sweep(d: *Devices) void {
        var n: usize = 0;
        for (0..d.len) |i| if (d.all[i].seen) {
            if (n != i) d.all[n] = d.all[i];
            d.all[n].seen = false;
            n += 1;
        };
        d.len = n;
    }
    pub fn slice(d: *const Devices) []const Device {
        return d.all[0..d.len];
    }
};

pub const Past = struct {
    /// Percent.
    all: Track = .{},
    cpus: []Cpu = &.{},
    lock_wait_known: bool = false,
    /// Bytes.
    memory: Track = .{},
    /// Degrees Celsius: the hottest processor.
    heat: Track = .{},
    heat_known: bool = false,
    disks: Devices = .{},
    cards: Devices = .{},

    pub fn deinit(p: *Past, a: std.mem.Allocator) void {
        a.free(p.cpus);
    }

    /// `now` follows `then`. `now.since(then)` has been called.
    pub fn add(p: *Past, a: std.mem.Allocator, now: *const Sample, then: *const Sample) error{OutOfMemory}!void {
        if (now.cores.len != p.cpus.len) {
            const more = try a.alloc(Cpu, now.cores.len);
            @memset(more, .{});
            const n = @min(more.len, p.cpus.len);
            @memcpy(more[0..n], p.cpus[0..n]);
            a.free(p.cpus);
            p.cpus = more;
        }
        const ns: ?u64 = if (now.at) |x| if (then.at) |y| if (x > y) x - y else null else null else null;
        const seconds: ?f32 = if (ns) |n| @as(f32, @floatFromInt(n)) / std.time.ns_per_s else null;
        // A time in which nobody looked is a gap, and not made shorter.
        const gap: usize = if (seconds) |s| @intFromFloat(std.math.clamp(@round(s) - 1, 0, Track.size)) else 0;

        push(&p.all, gap, if (now.busy) |b| @as(f32, @floatFromInt(b)) / 10 else null);
        push(&p.memory, gap, if (now.memory) |m| @floatFromInt(m.total - m.free) else null);
        p.lock_wait_known = false;
        // That file is made anew once a second: read twice in between, it says nothing new.
        const vitals: ?f32 = if (now.vitals_at) |x| if (then.vitals_at) |y| if (x > y) @as(f32, @floatFromInt(x - y)) / std.time.ns_per_s else null else null else null;
        const same = now.vitals_at != null and std.meta.eql(now.vitals_at, then.vitals_at);
        var heat: ?u64 = null;
        for (p.cpus, now.cores, 0..) |*c, x, i| {
            const was: sample.Core = if (i < then.cores.len) then.cores[i] else .{};
            push(&c.busy, gap, busy(x.cpu, was.cpu));
            push(&c.lock_wait, gap, if (same) c.lock_wait.last() else if (rate(x.lock_wait, was.lock_wait, vitals)) |r| @min(100, r / std.time.ns_per_s * 100) else null);
            c.kilohertz = x.kilohertz;
            c.celsius = x.celsius;
            c.queue = x.queue;
            if (x.lock_wait != null) p.lock_wait_known = true;
            if (x.celsius) |d| heat = @max(heat orelse 0, d);
        }
        p.heat_known = heat != null;
        push(&p.heat, gap, if (heat) |d| @floatFromInt(d) else null);

        p.disks.known = now.disks != null;
        var in: ?f32 = null;
        var out: ?f32 = null;
        for (now.disks orelse &.{}) |x| {
            const d = p.disks.get(x.name) orelse continue;
            d.seen = true;
            const was = named(proc.Disk, then.disks, x.name);
            const r = if (was) |w| rate(x.read, w.read, seconds) else null;
            const s = if (was) |w| rate(x.written, w.written, seconds) else null;
            push(&d.in, gap, r);
            push(&d.out, gap, s);
            const health: sample.Health = now.health(x.name) orelse .{ .name = x.name };
            d.celsius = health.celsius;
            d.worn = health.worn;
            d.failures = health.errors;
            d.ins = if (was) |w| rate(x.reads, w.reads, seconds) else null;
            d.outs = if (was) |w| rate(x.writes, w.writes, seconds) else null;
            d.busy = if (was) |w| if (rate(x.busy, w.busy, seconds)) |b| @min(100, b / 10) else null else null;
            sum(&in, r);
            sum(&out, s);
        }
        push(&p.disks.in, gap, in);
        push(&p.disks.out, gap, out);
        p.disks.sweep();

        p.cards.known = now.cards != null;
        in = null;
        out = null;
        for (now.cards orelse &.{}) |x| {
            const d = p.cards.get(x.name) orelse continue;
            d.seen = true;
            const was = named(proc.Card, then.cards, x.name);
            const r = if (was) |w| rate(x.received, w.received, seconds) else null;
            const s = if (was) |w| rate(x.sent, w.sent, seconds) else null;
            push(&d.in, gap, r);
            push(&d.out, gap, s);
            d.ins = if (was) |w| rate(x.frames_in, w.frames_in, seconds) else null;
            d.outs = if (was) |w| rate(x.frames_out, w.frames_out, seconds) else null;
            d.errors = x.errors;
            d.dropped = x.dropped;
            sum(&in, r);
            sum(&out, s);
        }
        push(&p.cards.in, gap, in);
        push(&p.cards.out, gap, out);
        p.cards.sweep();
    }
};

fn push(t: *Track, gap: usize, v: ?f32) void {
    for (0..gap) |_| t.push(null);
    t.push(v);
}

fn sum(to: *?f32, v: ?f32) void {
    to.* = (to.* orelse 0) + (v orelse return);
}

fn named(comptime T: type, list: ?[]T, name: []const u8) ?T {
    for (list orelse return null) |x| if (std.mem.eql(u8, x.name, name)) return x;
    return null;
}

/// In a second. A counter that went back began anew: nothing can be said.
fn rate(now: ?u64, then: ?u64, seconds: ?f32) ?f32 {
    const a = now orelse return null;
    const b = then orelse return null;
    const s = seconds orelse return null;
    return if (a < b) null else @as(f32, @floatFromInt(a - b)) / s;
}

fn busy(now: ?proc.Cpu, then: ?proc.Cpu) ?f32 {
    const a = now orelse return null;
    const b = then orelse return null;
    if (a.all <= b.all or a.busy < b.busy) return null;
    return @min(100, @as(f32, @floatFromInt(a.busy - b.busy)) * 100 / @as(f32, @floatFromInt(a.all - b.all)));
}

const testing = std.testing;

fn sampleOf(stat: []const u8, vitals: []const u8, disks: []const u8, cards: []const u8, at: u64) !Sample {
    var s: Sample = .{ .arena = .init(testing.allocator), .at = at * std.time.ns_per_ms };
    errdefer s.arena.deinit();
    try s.addStat(stat);
    try s.addVitals(vitals);
    try s.addDisks(disks);
    try s.addCards(cards);
    return s;
}

const net = "Inter-|   Receive                                                |  Transmit\n face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n    lo: 500 5 0 0 0 0 0 0 500 5 0 0 0 0 0 0\n";

test "how a disk is, by its name" {
    var then = try sampleOf("cpu 1 0 0 1\n", "", " 8 0 sda 10 0 100 5 20 0 200 9 0 30 14\n 8 16 sdb 10 0 100 5 20 0 200 9 0 30 14\n", "", 1);
    defer then.arena.deinit();
    var now = try sampleOf("cpu 2 0 0 2\n", "package.watts 12\nchipset.celsius 52\ndisk.sda.celsius 41\ndisk.sda.worn 3\ndisk.sda.hours 9\ndisk.sda.errors 2\ndisk. 4\ndisk.sdb.celsius x\n", " 8 0 sda 10 0 100 5 20 0 200 9 0 30 14\n 8 16 sdb 10 0 100 5 20 0 200 9 0 30 14\n", "", 1001);
    defer now.arena.deinit();
    var p: Past = .{};
    defer p.deinit(testing.allocator);
    try p.add(testing.allocator, &now, &then);
    try testing.expectEqual(52, now.chipset.?);
    try testing.expectEqual(12, now.watts.?);
    const d = p.disks.slice();
    try testing.expect(d[0].celsius.? == 41 and d[0].worn.? == 3 and d[0].failures.? == 2);
    try testing.expect(d[1].celsius == null and d[1].worn == null and d[1].failures == null);
    // What it does not say any more is not shown any more.
    try p.add(testing.allocator, &then, &now);
    try testing.expect(p.disks.slice()[0].celsius == null);
}
test "rates are of the time between, and what is not counted is not there" {
    var none: Sample = .{ .arena = .init(testing.allocator) };
    defer none.arena.deinit();
    var a = try sampleOf("cpu 100 0 0 100\ncpu0 50 0 0 50\ncpu1 50 0 0 50\n", "at_ns 900\ninterrupts 7\nqueue 3\ncpu0.lock_wait_ns 1000\nnew.thing 4\ncpu1.khz 3400000\ncpu1.celsius 61\n", " 8 0 sda 10 0 100 5 20 0 200 9 0 30 14\n 8 1 sda1 9 0 90 5 20 0 200 9 0 30 14\n 7 0 loop0 0 0 0 0 0 0 0 0 0 0 0\n", net ++ "  eth0: 1000 10 1 0 0 0 0 0 2000 20 0 3 0 0 0 0\n", 1000);
    defer a.arena.deinit();
    try testing.expectEqual(3, a.queue.?);
    var b = try sampleOf("cpu 250 0 0 150\ncpu0 150 0 0 50\ncpu1 100 0 0 100\n", "at_ns 2000000900\ncpu0.lock_wait_ns 500001000\ncpu1.khz 3400000\ncpu1.celsius 63\n", " 8 0 sda 30 0 2100 5 20 0 200 9 0 1030 14\n", net ++ "  eth0: 5000 30 1 0 0 0 0 0 2000 20 0 3 0 0 0 0\n", 3000);
    defer b.arena.deinit();
    var p: Past = .{};
    defer p.deinit(testing.allocator);
    a.since(&none);
    try p.add(testing.allocator, &a, &none);
    try testing.expect(p.cpus.len == 2 and p.cpus[0].busy.last() == null and p.disks.len == 1 and p.disks.in.last() == null);
    b.since(&a);
    try p.add(testing.allocator, &b, &a);
    try testing.expectEqual(75, p.all.last().?);
    try testing.expectEqual(100, p.cpus[0].busy.last().?);
    try testing.expectEqual(50, p.cpus[1].busy.last().?);
    // Half a second of two.
    try testing.expectApproxEqAbs(25, p.cpus[0].lock_wait.last().?, 0.01);
    try testing.expect(p.lock_wait_known and p.cpus[1].lock_wait.last() == null and p.cpus[0].celsius == null);
    try testing.expectEqual(63, p.heat.last().?);
    try testing.expectEqualStrings("sda", p.disks.all[0].name());
    try testing.expectEqual(2000 * 512 / 2, p.disks.all[0].in.last().?);
    try testing.expectEqual(0, p.disks.all[0].out.last().?);
    try testing.expectEqual(10, p.disks.all[0].ins.?);
    try testing.expectEqual(50, p.disks.all[0].busy.?);
    try testing.expectEqual(2000, p.cards.in.last().?);
    try testing.expect(p.cards.len == 1 and p.cards.all[0].errors == 1 and p.cards.all[0].dropped == 3);
    // Two seconds went by: the one between was not looked at.
    try testing.expect(std.math.isNan(p.memory.at(Track.size - 1)) and std.math.isNan(p.all.at(Track.size - 2)));
    // The disk is pulled out, and this system stops counting.
    var c = try sampleOf("cpu 0 0 0 0\n", "", "", net, 4000);
    defer c.arena.deinit();
    c.since(&b);
    try p.add(testing.allocator, &c, &b);
    try testing.expect(p.cpus.len == 0 and p.disks.len == 0 and p.disks.known and p.all.last() == null and !p.heat_known);
}

test "parts of disks" {
    for ([_][2][]const u8{ .{ "sda1", "sda" }, .{ "nvme0n1p2", "nvme0n1" }, .{ "vdb12", "vdb" } }) |x| try testing.expect(proc.partOf(x[0], x[1]));
    for ([_][2][]const u8{ .{ "sdab", "sda" }, .{ "nvme0n12", "nvme0n1" }, .{ "sda", "sda" }, .{ "sdb1", "sda" }, .{ "md0p", "md0" } }) |x| try testing.expect(!proc.partOf(x[0], x[1]));
}
