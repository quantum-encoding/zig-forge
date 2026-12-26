//! history SECONDS CLIENTS SEED KEYFILE ADDR:PORT...
//!
//! Clients that work on a few keys of a running cluster, and what they asked and were told, as lines of JSON for
//! `tools/judge`. A write whose fate is open has no end.

const std = @import("std");
const lib = @import("kv").lib;
const net = lib.net;

const Line = struct { client: usize, op: []const u8, key: []const u8, value: []const u8 = "", expect: u64 = 0, begin: u64, end: ?u64 = null, ok: bool = false, version: u64 = 0, got: []const u8 = "" };

var lock: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var began: u64 = 0;

fn nanoseconds() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec)) - began;
}

fn say(l: Line) void {
    var buf: [1000]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    std.json.Stringify.value(l, .{}, &w) catch @panic("line too long");
    w.writeByte('\n') catch @panic("line too long");
    _ = std.c.pthread_mutex_lock(&lock);
    defer _ = std.c.pthread_mutex_unlock(&lock);
    if (std.c.write(1, w.buffered().ptr, w.end) != w.end) @panic("cannot write");
}

fn work(id: usize, seed: u64, until: u64, key: lib.Key, nodes: []const lib.Address) void {
    const gpa = std.heap.c_allocator;
    var prng: std.Random.DefaultPrng = .init(seed +% id);
    const r = prng.random();
    var c = lib.Client.init(gpa, nodes, .{ .key = key, .timeout_ms = if (id % 2 == 0) 3000 else 400, .attempt_ms = 300 }) catch @panic("no client");
    defer c.deinit();
    var n: u64 = 0;
    var seen: u64 = 0;
    while (nanoseconds() < until) : (n += 1) {
        const k = ([_][]const u8{ "a", "b", "c" })[r.uintLessThan(usize, 3)];
        var text: [40]u8 = undefined;
        const value = std.fmt.bufPrint(&text, "{d}-{d}", .{ id, n }) catch "";
        var l: Line = .{ .client = id, .op = "get", .key = k, .begin = nanoseconds() };
        const failed = switch (r.uintLessThan(u8, 10)) {
            0...4 => if (c.get(k)) |got| failed: {
                l.end = nanoseconds();
                if (got) |v| {
                    l.ok = true;
                    l.version = v.version;
                    seen = v.version;
                    l.got = gpa.dupe(u8, v.value) catch "";
                    v.deinit(gpa);
                }
                break :failed false;
            } else |_| true,
            5, 6 => failed: {
                l.op = "set";
                l.value = value;
                l.version = c.set(k, value, 0) catch break :failed true;
                l.end = nanoseconds();
                l.ok = true;
                break :failed false;
            },
            7 => failed: {
                l.op = "delete";
                l.ok = c.delete(k) catch break :failed true;
                l.end = nanoseconds();
                break :failed false;
            },
            else => failed: {
                l.op = "cas";
                l.value = value;
                l.expect = if (r.uintLessThan(u8, 3) == 0) 0 else seen;
                const x = c.cas(k, l.expect, value, 0) catch break :failed true;
                l.end = nanoseconds();
                switch (x) {
                    .done => |v| {
                        l.ok = true;
                        l.version = v;
                    },
                    .other_version => |v| l.version = v,
                }
                break :failed false;
            },
        };
        // A read without an answer says nothing.
        if (failed and std.mem.eql(u8, l.op, "get")) continue;
        say(l);
        if (l.got.len > 0) gpa.free(l.got);
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 6) return error.Usage;
    const seconds = try std.fmt.parseInt(u64, args[1], 10);
    const seed = try std.fmt.parseInt(u64, args[3], 10);
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[4], arena, .limited(4096));
    const key = try lib.secure.keyFrom(text);
    const nodes = try arena.alloc(lib.Address, args.len - 5);
    for (nodes, args[5..]) |*n, a| n.* = try .parse(a);
    began = nanoseconds();
    const threads = try arena.alloc(std.Thread, try std.fmt.parseInt(usize, args[2], 10));
    for (threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, work, .{ i, seed, seconds * 1_000_000_000, key, nodes });
    for (threads) |t| t.join();
}
