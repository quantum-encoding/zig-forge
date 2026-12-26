//! What the messages of one peer cost at most, with torrents that make them expensive. A torrent's
//! hashes are made up: nothing here gets as far as to check them.

const std = @import("std");
const bt = @import("zig_bittorrent");
const Counter = @import("counter.zig").Counter;
const wire = bt.wire;
const Swarm = bt.swarm.Swarm;

fn milliseconds() f64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.sec)) * 1e3 + @as(f64, @floatFromInt(ts.nsec)) / 1e6;
}

fn read(_: *anyopaque, _: u32, _: u32, out: []u8) error{StorageFailed}!void {
    @memset(out, 0);
}
fn write(_: *anyopaque, _: u32, _: []const u8) error{StorageFailed}!void {}

/// An info dictionary of version 2 with files of one length.
fn info(a: std.mem.Allocator, files: usize, length: u64, piece_length: u32) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try w.writer.writeAll("d9:file treed");
    for (0..files) |i| try w.writer.print("8:{d:0>8}d0:d6:lengthi{d}e11:pieces root32:{d:0>32}ee", .{ i, length, i });
    try w.writer.print("e12:meta versioni2e4:name1:t12:piece lengthi{d}ee", .{piece_length});
    return w.toOwnedSlice();
}

const Case = struct {
    name: []const u8,
    files: usize,
    length: u64,
    piece_length: u32 = 16384,
    seed: bool = false,
    /// Said once, then `again` in one `receive` each time.
    first: []const wire.Message,
    again: []const wire.Message,
    times: usize,
    reads: bool = true,
};

fn run(gpa: std.mem.Allocator, c: Case) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try info(a, c.files, c.length, c.piece_length);
    var counter: Counter = .{ .under = gpa };
    var reading: std.heap.ArenaAllocator = .init(counter.allocator());
    defer reading.deinit();
    const t0 = milliseconds();
    const m = try bt.metainfo.parseInfo(reading.allocator(), text);
    std.debug.print("{s}: {d:.1} MiB of metadata read in {d:.0} ms with {d:.0} MiB; ", .{ c.name, mib(text.len), milliseconds() - t0, mib(counter.most) });
    var prng: std.Random.DefaultPrng = .init(1);
    var held: Counter = .{ .under = gpa };
    var s: Swarm = try .init(held.allocator(), .{ .metainfo = m }, .{ .peer_id = @splat('a') }, prng.random());
    defer s.deinit();
    var have: std.DynamicBitSetUnmanaged = if (c.seed) try .initFull(a, m.piece_count) else try .initEmpty(a, m.piece_count);
    var nothing: u8 = 0;
    try s.start(.{ .ctx = &nothing, .readFn = read, .writeFn = write }, &have, 1000);
    const id = try s.add(false, null, 1000);
    const h: wire.Handshake = .{ .reserved = .{ .fast = true, .extensions = true }, .hash = m.v2.?[0..20].*, .peer_id = @splat('r') };
    try s.receive(id, &h.encode(), 1000);
    for (c.first) |x| try s.receive(id, wire.encode(x).slice(), 1000);
    var once: std.ArrayList(u8) = .empty;
    for (c.again) |x| try once.appendSlice(a, wire.encode(x).slice());
    var most: f64 = 0;
    const begin = milliseconds();
    var n: usize = 0;
    while (n < c.times and milliseconds() - begin < 5000) : (n += 1) {
        const t = milliseconds();
        try s.receive(id, once.items, 1000);
        most = @max(most, milliseconds() - t);
        if (c.reads) try s.sent(id, s.output(id).len, 1000);
    }
    const took = milliseconds() - begin;
    const gone = while (s.nextEvent()) |e| {
        if (e == .close) break true;
    } else false;
    std.debug.print("{d} times {d} octets: {d:.3} ms each, {d:.1} at most, {d:.0} MiB held{s}\n", .{ n, once.items.len, took / @as(f64, @floatFromInt(n)), most, mib(held.most), if (gone) ", closed" else "" });
}

fn mib(n: usize) f64 {
    return @as(f64, @floatFromInt(n)) / (1 << 20);
}

/// Documents of 12 MiB, which a magnet link's metadata may have, made to need much memory.
fn documents(gpa: std.mem.Allocator) !void {
    for ([_][]const u8{ "i0e", "le", "de", "0:", "li0ee", "lllleeee" }) |small| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var text: std.ArrayList(u8) = .empty;
        try text.append(arena.allocator(), 'l');
        for (0..@min((12 << 20) / small.len, bt.limits.max_values / @max(1, std.mem.count(u8, small, "l") + std.mem.count(u8, small, "0e")) - 1)) |_| try text.appendSlice(arena.allocator(), small);
        try text.append(arena.allocator(), 'e');
        var counter: Counter = .{ .under = gpa };
        var reading: std.heap.ArenaAllocator = .init(counter.allocator());
        defer reading.deinit();
        const t = milliseconds();
        _ = try bt.bencode.parse(reading.allocator(), text.items, .{});
        std.debug.print("a list of \"{s}\", {d:.1} MiB: {d:.0} ms, {d:.0} MiB\n", .{ small, mib(text.items.len), milliseconds() - t, mib(counter.most) });
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    try documents(gpa);
    const last: wire.Message = .{ .hash_request = .{ .root = "00000000000000000000000000199999".*, .base = 0, .index = 0, .length = 2, .proof_layers = 0 } };
    const none: wire.Message = .{ .hash_request = .{ .root = @splat('0'), .base = 63, .index = 0, .length = 2, .proof_layers = 0 } };
    const one: wire.Message = .{ .request = .{ .piece = 0, .begin = 0, .length = 1 } };
    for ([_]Case{
        .{ .name = "pieces whose hashes are not known", .files = 1, .length = 1 << 36, .first = &.{ .have_all, .unchoke }, .again = &.{.keep_alive}, .times = 1000 },
        .{ .name = "the same, unchoked again and again", .files = 1, .length = 1 << 36, .first = &.{.have_all}, .again = &.{ .choke, .unchoke }, .times = 1000 },
        .{ .name = "many files, hashes not known", .files = 200_000, .length = 40_000, .first = &.{ .have_all, .unchoke }, .again = &.{.keep_alive}, .times = 1000 },
        .{ .name = "many files, one piece each", .files = 200_000, .length = 16384, .first = &.{ .have_all, .unchoke }, .again = &.{.keep_alive}, .times = 1000 },
        .{ .name = "hash requests, many files", .files = 200_000, .length = 32768, .piece_length = 32768, .seed = true, .first = &.{.interested}, .again = &.{last}, .times = 10_000 },
        .{ .name = "hash requests for nothing, many files", .files = 200_000, .length = 32768, .piece_length = 32768, .seed = true, .first = &.{.interested}, .again = &.{none}, .times = 10_000 },
        .{ .name = "one octet of a block of 64 MiB pieces", .files = 1, .length = 1 << 30, .piece_length = 1 << 26, .seed = true, .first = &.{.interested}, .again = &.{one}, .times = 100_000 },
        .{ .name = "requests taken back, no answer read", .files = 1, .length = 1 << 30, .seed = true, .first = &.{.interested}, .again = &.{ one, .{ .cancel = one.request } }, .times = 3_000_000, .reads = false },
        .{ .name = "interested and not, no answer read", .files = 1, .length = 1 << 30, .seed = true, .first = &.{.interested}, .again = &.{ .not_interested, .interested }, .times = 3_000_000, .reads = false },
    }) |c| try run(gpa, c);
}
