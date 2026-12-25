//! fuzz SECONDS SEED: damages messages and gives them to every decoder, with the input and all
//! memory against unreadable pages. Stops with the input in hex at the first wrong answer.
//! fuzz time: what hostile messages of two sizes cost.

const std = @import("std");
const pb = @import("protobuf");
const protos = @import("protos");
const guard = @import("guard");
const exercise = @import("exercise");

const Two = protos.@"two.proto".Main;
const Three = protos.@"three.proto".Main;
const Edition = protos.@"edition.proto".Main;

const tokens = [_][]const u8{
    "{",    "}",                    "[",                                        "]",    ",",        ":",    "null", "true", "\"\"", "\"@type\":", "\"type.googleapis.com/google.protobuf.Any\"", "\"value\":", "1e",       "-",    "\\u",  "\\ud83d", "\"NaN\"", "9223372036854775808", "\"[test.two.extra_int]\":",
    "\x80", "\xff\xff\xff\xff\x0f", "\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01", "\x4a", "\x4a\x02", "\x0b", "\x0c", "\x6b", "\x6c", "\x92\x01",   "\x9a\x01",                                    "\x5a",       "\xa2\x06", "\x33", "\x34",
};

fn now() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2) return time(init.gpa);
    const seconds = try std.fmt.parseInt(u64, args[1], 10);
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[2], 10));
    const random = prng.random();

    var seeds: std.ArrayList(struct { usize, []const u8 }) = .empty;
    var lines = std.mem.tokenizeScalar(u8, exercise.cases, '\n');
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var parts = std.mem.splitScalar(u8, line, '\t');
        const name = parts.next().?;
        const which: usize = if (std.mem.startsWith(u8, name, "test.two")) 0 else if (std.mem.startsWith(u8, name, "test.three")) 1 else 2;
        const hex = parts.next().?;
        try seeds.append(init.arena.allocator(), .{ which, try std.fmt.hexToBytes(try init.arena.allocator().alloc(u8, hex.len / 2), hex) });
        try seeds.append(init.arena.allocator(), .{ which, parts.next().? });
    }

    const outside = guard.Place.end.allocator();
    const end = now() + seconds * 1_000_000_000;
    var count: usize = 0;
    var buf: [4096]u8 = undefined;
    while (now() < end) : (count += 1) {
        const seed = seeds.items[random.uintLessThan(usize, seeds.items.len)];
        var n: usize = @min(seed[1].len, 1024);
        @memcpy(buf[0..n], seed[1][0..n]);
        for (0..random.intRangeAtMost(usize, 1, 5)) |_| {
            const at = random.uintAtMost(usize, n);
            const piece = switch (random.uintLessThan(u8, 6)) {
                0 => {
                    n = at;
                    continue;
                },
                1 => {
                    if (at < n) buf[at] ^= @as(u8, 1) << random.int(u3);
                    continue;
                },
                2 => {
                    if (at < n) buf[at] = random.int(u8);
                    continue;
                },
                3 => { // take some out
                    const k = random.uintAtMost(usize, @min(n - at, 8));
                    std.mem.copyForwards(u8, buf[at .. n - k], buf[at + k .. n]);
                    n -= k;
                    continue;
                },
                4 => tokens[random.uintLessThan(usize, tokens.len)],
                else => blk: { // a part of another
                    const other = seeds.items[random.uintLessThan(usize, seeds.items.len)][1];
                    const from = random.uintAtMost(usize, other.len);
                    break :blk other[from..][0..random.uintAtMost(usize, @min(other.len - from, 200))];
                },
            };
            if (n + piece.len > buf.len) continue;
            std.mem.copyBackwards(u8, buf[at + piece.len .. n + piece.len], buf[at..n]);
            @memcpy(buf[at..][0..piece.len], piece);
            n += piece.len;
        }
        const input = try outside.alloc(u8, n);
        defer outside.free(input);
        @memcpy(input, buf[0..n]);
        var state: std.heap.ArenaAllocator = .init(outside);
        defer state.deinit();
        const arena = state.allocator();
        (switch (seed[0]) {
            0 => exercise.exercise(Two, arena, input),
            1 => exercise.exercise(Three, arena, input),
            else => exercise.exercise(Edition, arena, input),
        }) catch |err| {
            std.debug.print("{t}: message {d}, {x}\n{s}\n", .{ err, seed[0], input, input });
            std.process.exit(1);
        };
    }
    std.debug.print("{d} inputs\n", .{count});
}

const Shape = struct { name: []const u8, json: bool, before: []const u8 = "", part: []const u8, after: []const u8 = "", numbered: bool = false };

fn time(gpa: std.mem.Allocator) !void {
    const shapes = [_]Shape{
        .{ .name = "unknown fields", .json = false, .part = "\xf8\x3f\x01" },
        .{ .name = "unknown fields in parts of one child", .json = false, .part = "\x4a\x03\xf8\x3f\x01" },
        .{ .name = "unknown fields two deep", .json = false, .part = "\x4a\x05\x4a\x03\xf8\x3f\x01" },
        .{ .name = "one number at a time", .json = false, .part = "\x28\x01" },
        .{ .name = "numbers in parts of one child", .json = false, .part = "\x4a\x02\x28\x01" },
        .{ .name = "numbers in packed parts", .json = false, .part = "\x2a\x01\x01" },
        .{ .name = "empty children", .json = false, .part = "\x52\x00" },
        .{ .name = "map entries, one key", .json = false, .part = "\x5a\x05\x0a\x01k\x10\x01" },
        .{ .name = "oneof, another member each time", .json = false, .part = "\x6a\x00\x72\x00" },
        .{ .name = "oneof message in parts", .json = false, .part = "\x72\x02\x28\x01" },
        .{ .name = "unknown groups", .json = false, .part = "\xfb\x3e\xfb\x3e\xfc\x3e\xfc\x3e" },
        .{ .name = "JSON numbers", .json = true, .before = "{\"numbers\":[1", .part = ",1", .after = "]}" },
        .{ .name = "JSON children", .json = true, .before = "{\"children\":[{}", .part = ",{}", .after = "]}" },
        .{ .name = "JSON map", .json = true, .before = "{\"counts\":{\"x\":1", .part = ",\"%\":1", .after = "}}", .numbered = true },
        .{ .name = "JSON struct", .json = true, .before = "{\"tree\":{\"x\":1", .part = ",\"%\":[]", .after = "}}", .numbered = true },
        .{ .name = "JSON unknown members", .json = true, .before = "{\"id\":1", .part = ",\"%\":1", .after = "}", .numbered = true },
        .{ .name = "JSON long string", .json = true, .before = "{\"name\":\"", .part = "\\n", .after = "\"}" },
        .{ .name = "JSON long number", .json = true, .before = "{\"id\":0.", .part = "0", .after = "}" },
        .{ .name = "JSON long double", .json = true, .before = "{\"real\":0.", .part = "1", .after = "}" },
        .{ .name = "JSON mask", .json = true, .before = "{\"mask\":\"a", .part = ",a", .after = "\"}" },
        .{ .name = "JSON Any in Any, type last", .json = true, .before = "{\"any\":", .part = "{\"value\":", .after = "" },
        .{ .name = "JSON blanks", .json = true, .before = "{", .part = " ", .after = "}" },
    };
    for (shapes) |s| {
        var took: [2]f64 = undefined;
        var said: []const u8 = "";
        for (&took, [_]usize{ 1 << 20, 4 << 20 }) |*t, size| {
            var state: std.heap.ArenaAllocator = .init(gpa);
            defer state.deinit();
            var text: std.ArrayList(u8) = .empty;
            const a = state.allocator();
            try text.appendSlice(a, s.before);
            var i: usize = 0;
            while (text.items.len < size) : (i += 1) {
                if (s.numbered) {
                    const at = std.mem.indexOfScalar(u8, s.part, '%').?;
                    try text.print(a, "{s}{d}{s}", .{ s.part[0..at], i, s.part[at + 1 ..] });
                } else try text.appendSlice(a, s.part);
            }
            try text.appendSlice(a, s.after);
            var work: std.heap.ArenaAllocator = .init(gpa);
            defer work.deinit();
            const start = now();
            said = "accepted";
            if (s.json) {
                if (pb.json.decode(Three, work.allocator(), text.items, .{ .ignore_unknown = true, .registry = exercise.registry, .max_memory = 1 << 30 })) |m| {
                    _ = try pb.json.encodeAlloc(work.allocator(), m, .{ .registry = exercise.registry });
                } else |err| said = @errorName(err);
            } else if (pb.decode(Three, work.allocator(), text.items, .{ .max_memory = 1 << 30 })) |m| {
                _ = try pb.encodeAlloc(work.allocator(), m);
            } else |err| said = @errorName(err);
            t.* = @as(f64, @floatFromInt(now() - start)) / 1e6;
        }
        std.debug.print("{s:<40} 1 MiB {d:>8.1} ms   4 MiB {d:>8.1} ms   {s}{s}\n", .{ s.name, took[0], took[1], said, if (took[1] > 20 and took[1] > 8 * took[0]) "   MORE THAN LINEAR" else "" });
    }
}
