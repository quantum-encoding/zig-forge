//! The runtime with generated messages: against the encoding guide, against what Google's
//! Python runtime wrote (golden/cases.txt), and with hostile input.

const std = @import("std");
const pb = @import("protobuf");
const protos = @import("protos");
const guard = @import("guard.zig");
const testing = std.testing;

const Two = protos.@"two.proto";
const Three = protos.@"three.proto";
const Edition = protos.@"edition.proto";
const Names = protos.@"names.proto";

const exercise = @import("exercise.zig").exercise;
const registry = @import("exercise.zig").registry;

fn arenaOf(state: *std.heap.ArenaAllocator) std.mem.Allocator {
    state.* = .init(testing.allocator);
    return state.allocator();
}

fn hex(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    return std.fmt.hexToBytes(try arena.alloc(u8, s.len / 2), s);
}

// ---- protobuf.dev/programming-guides/encoding ----

test "encoding guide: varints, strings, packed, zigzag" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    // "optional int32 a = 1" set to 150.
    const one = try pb.encodeAlloc(arena, Three.Main{ .id = 150 });
    try testing.expectEqualSlices(u8, &.{ 0x08, 0x96, 0x01 }, one);
    // Field 6 packed with 3, 270 and 86942, read into a field that is not packed.
    const numbers = try pb.decode(Three.Main, arena, &.{ 0x32, 0x06, 0x03, 0x8e, 0x02, 0x9e, 0xa7, 0x05 }, .{});
    try testing.expectEqualSlices(u32, &.{ 3, 270, 86942 }, numbers.loose);
    for ([_]struct { i64, u64 }{ .{ 0, 0 }, .{ -1, 1 }, .{ 1, 2 }, .{ -2, 3 }, .{ 0x7fffffff, 0xfffffffe }, .{ -0x80000000, 0xffffffff } }) |v| {
        try testing.expectEqual(v[1], pb.wire.zigzag(v[0]));
        try testing.expectEqual(v[0], pb.wire.unzigzag(v[1]));
    }
    // "-2 is 0xfe 0xff ... 0x01": ten octets.
    const minus = try pb.encodeAlloc(arena, Three.Main{ .id = -2 });
    try testing.expectEqualSlices(u8, &.{ 0x08, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 }, minus);
}

// ---- goldens ----

/// Calls `check` for each line of cases.txt with the type of its message.
fn eachCase(context: anytype, comptime check: anytype) !void {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("golden/cases.txt"), '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        count += 1;
        var parts = std.mem.splitScalar(u8, line, '\t');
        const name = parts.next().?;
        const octets = parts.next().?;
        const text = parts.next().?;
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const bytes = try hex(state.allocator(), octets);
        errdefer std.debug.print("case: {s}\n", .{line});
        var known = false;
        inline for (.{ Two.Main, Three.Main, Edition.Main }) |T| if (std.mem.eql(u8, name, T._pb.name)) {
            known = true;
            try check(context, T, state.allocator(), bytes, text);
        };
        try testing.expect(known);
    }
    try testing.expect(count >= 38);
}

test "goldens: binary to binary, octet for octet" {
    try eachCase({}, struct {
        fn check(_: void, comptime T: type, arena: std.mem.Allocator, bytes: []const u8, _: []const u8) !void {
            const msg = try pb.decode(T, arena, bytes, .{});
            try testing.expectEqualSlices(u8, bytes, try pb.encodeAlloc(arena, msg));
        }
    }.check);
}

test "goldens: JSON to binary, octet for octet" {
    try eachCase({}, struct {
        fn check(_: void, comptime T: type, arena: std.mem.Allocator, bytes: []const u8, text: []const u8) !void {
            const msg = try pb.json.decode(T, arena, text, .{ .registry = registry });
            try testing.expectEqualSlices(u8, bytes, try pb.encodeAlloc(arena, msg));
        }
    }.check);
}

fn same(a: std.json.Value, b: std.json.Value) bool {
    switch (a) {
        .object => |x| {
            if (b != .object or x.count() != b.object.count()) return false;
            for (x.keys(), x.values()) |k, v| {
                const other = b.object.get(k) orelse return false;
                // A float field: the shortest digits differ between the two, the float does not.
                if (std.mem.eql(u8, k, "small") and number(v) != null and number(other) != null) {
                    if (@as(f32, @floatCast(number(v).?)) != @as(f32, @floatCast(number(other).?))) return false;
                } else if (!same(v, other)) return false;
            }
            return true;
        },
        .array => |x| {
            if (b != .array or x.items.len != b.array.items.len) return false;
            for (x.items, b.array.items) |v, w| if (!same(v, w)) return false;
            return true;
        },
        .string => |x| return b == .string and std.mem.eql(u8, x, b.string),
        .bool => |x| return b == .bool and x == b.bool,
        .null => return b == .null,
        else => return number(a) != null and number(a) == number(b),
    }
}

fn number(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

test "goldens: binary to JSON" {
    try eachCase({}, struct {
        fn check(_: void, comptime T: type, arena: std.mem.Allocator, bytes: []const u8, text: []const u8) !void {
            const msg = try pb.decode(T, arena, bytes, .{});
            const ours = try pb.json.encodeAlloc(arena, msg, .{ .registry = registry });
            errdefer std.debug.print("ours: {s}\n", .{ours});
            const a = try std.json.parseFromSliceLeaky(std.json.Value, arena, ours, .{});
            const b = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
            try testing.expect(same(a, b));
        }
    }.check);
}

// ---- API ----

test "extensions: get, set, remove" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    // id = 1, then extension 100 = 9 and 102 = "a", then unknown field 199.
    const bytes = [_]u8{ 0x08, 1, 0xa0, 0x06, 9, 0xb2, 0x06, 1, 'a', 0xb8, 0x0c, 1 };
    var msg = try pb.decode(Two.Main, arena, &bytes, .{});
    try testing.expectEqual(9, (try Two.extra_int.get(arena, &msg, .{})).?);
    try testing.expectEqualStrings("a", (try Two.extra_strings.get(arena, &msg, .{}))[0]);
    try Two.extra_int.set(arena, &msg, 300);
    try testing.expectEqual(300, (try Two.extra_int.get(arena, &msg, .{})).?);
    try Two.extra_int.set(arena, &msg, null);
    try testing.expectEqual(null, try Two.extra_int.get(arena, &msg, .{}));
    try testing.expectEqualSlices(u8, &.{ 0x08, 1, 0xb2, 0x06, 1, 'a', 0xb8, 0x0c, 1 }, try pb.encodeAlloc(arena, msg));
}

test "MessageSet: groups on the wire, extensions in the message" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    // group 1 { type_id(2) = 4242, message(3) = { x = 7 } }, as descriptor.proto and
    // coded wire_format.h of protobuf lay it out; then the same with the two swapped.
    const plain = [_]u8{ 0x0b, 0x10, 0x92, 0x21, 0x1a, 2, 0x08, 7, 0x0c };
    const swapped = [_]u8{ 0x0b, 0x1a, 2, 0x08, 7, 0x10, 0x92, 0x21, 0x0c };
    for ([_][]const u8{ &plain, &swapped }) |bytes| {
        const set = try pb.decode(Two.Set, arena, bytes, .{});
        try testing.expectEqual(7, (try Two.SetItem.item.get(arena, &set, .{})).?.x.?);
        try testing.expectEqualSlices(u8, &plain, try pb.encodeAlloc(arena, set));
    }
}

test "defaults, closed enums, last value wins, merging" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    try testing.expectEqualStrings("a\tb\"\xc3\xa9", Two.Main._defaults.name);
    try testing.expectEqualSlices(u8, "\x00\xffz", Two.Main._defaults.raw);
    try testing.expectEqual(Two.Main.Kind.TWO, Two.Main._defaults.kind);
    try testing.expectEqual(Two.Main.Kind.TWO, Two.Main.Kind.ZWEI);
    try testing.expectEqual(-std.math.inf(f32), Two.Main._defaults.inf);
    // kind = 77 has no name in a closed enum: it is an unknown field.
    const closed = try pb.decode(Two.Main, arena, &.{ 0x08, 1, 0x38, 77 }, .{});
    try testing.expectEqual(null, closed.kind);
    try testing.expectEqualSlices(u8, &.{ 0x38, 77 }, closed._unknown);
    // The parts of `child` are one message; its scalar is the last one.
    const merged = try pb.decode(Three.Main, arena, &.{ 0x4a, 2, 0x08, 1, 0x4a, 3, 0x1a, 1, 'n', 0x4a, 2, 0x08, 2 }, .{});
    try testing.expectEqual(2, merged.child.?.id);
    try testing.expectEqualStrings("n", merged.child.?.name);
    // Of two entries with one key the last counts, and `get` finds it.
    const counts = try pb.decode(Three.Main, arena, &.{ 0x5a, 5, 0x0a, 1, 'k', 0x10, 1, 0x5a, 5, 0x0a, 1, 'k', 0x10, 2, 0x5a, 5, 0x0a, 1, 'a', 0x10, 3 }, .{});
    try testing.expectEqual(2, counts.counts.entries.len);
    try testing.expectEqual(2, counts.counts.get("k").?);
    const by_hand: pb.Map([]const u8, i64) = .{ .entries = &.{ .{ .key = "z", .value = 1 }, .{ .key = "b", .value = 2 }, .{ .key = "z", .value = 3 } } };
    try testing.expectEqual(3, by_hand.get("z").?);
    try testing.expectEqual(3, (try pb.Map([]const u8, i64).init(arena, by_hand.entries)).get("z").?);
}

test "required fields" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    try testing.expectError(error.MissingRequired, pb.decode(Two.Main, arena, "", .{}));
    _ = try pb.decode(Two.Main, arena, "", .{ .check_required = false });
    try testing.expectError(error.MissingRequired, pb.encodeAlloc(arena, Two.Main{}));
    try testing.expectError(error.MissingRequired, pb.json.decode(Two.Main, arena, "{}", .{}));
    // Inside a oneof, a repeated message and a map.
    for ([_][]const u8{ "{\"inner\":{\"parent\":{}},\"id\":1}", "{\"id\":1,\"item\":[{}]}", "{\"id\":1,\"inners\":{\"a\":{\"parent\":{}}}}" }) |text|
        try testing.expectError(error.MissingRequired, pb.json.decode(Two.Main, arena, text, .{}));
}

test "awkward names compile and work" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    const msg: Names.type = .{ .@"error" = 1, ._pb_ = 2, ._unknown_ = 3, .@"union" = .{ .bool = true }, .uint8 = &.{ .type = &.{ .@"error" = 4 } } };
    const back = try pb.decode(Names.type, arena, try pb.encodeAlloc(arena, msg), .{});
    try testing.expectEqual(3, back._unknown_);
    try testing.expect(back.@"union".?.bool);
    try testing.expectEqualStrings("{\"error\":1,\"Pb\":2,\"Unknown\":3,\"bool\":true,\"uint8\":{\"type\":{\"error\":4}}}", try pb.json.encodeAlloc(arena, msg, .{}));
    try testing.expectEqualStrings("/test.names.struct/pub", Names.@"struct".@"pub".path);
    try testing.expectEqual(.client_stream, Names.@"struct".@"pub".kind);
    inline for (Names.@"struct"._methods) |M| _ = try pb.encodeAlloc(arena, M.Request{});
}

// ---- hostile input ----

test "lengths, tags and groups that are wrong" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    const cases = [_]struct { []const u8, anyerror }{
        .{ &.{0x08}, error.Truncated },
        .{ &.{ 0x08, 0x80 }, error.Truncated },
        .{ &.{ 0x08, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 }, error.InvalidVarint },
        .{ &.{ 0x1a, 5, 'a' }, error.Truncated },
        .{ &.{ 0x1a, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 }, error.Truncated },
        .{ &.{ 0x2a, 0xff, 0xff, 0xff, 0xff, 0x7f, 1 }, error.Truncated },
        .{ &.{ 0x2a, 2, 1, 0x80 }, error.Truncated },
        .{ &.{ 0xb9, 0x01, 1, 2, 3 }, error.Truncated },
        .{ &.{ 0x00, 0 }, error.InvalidTag },
        .{ &.{ 0x0e, 0 }, error.InvalidTag },
        .{ &.{ 0xf8, 0xff, 0xff, 0xff, 0x1f, 0 }, error.InvalidTag },
        .{ &.{0x0c}, error.UnexpectedEndGroup },
        .{ &.{ 0xfb, 0x7f, 0xf4, 0x7f }, error.UnexpectedEndGroup },
        .{ &.{ 0xfb, 0x7f }, error.Truncated },
        .{ &.{ 0x1a, 2, 0xc3, 0x28 }, error.InvalidUtf8 },
        .{ &.{ 0x1a, 3, 0xed, 0xa0, 0x80 }, error.InvalidUtf8 },
        .{ &.{ 0x5a, 4, 0x0a, 2, 0xc3, 0x28 }, error.InvalidUtf8 },
    };
    for (cases) |c| {
        errdefer std.debug.print("{x}\n", .{c[0]});
        try testing.expectError(c[1], pb.decode(Three.Main, arena, c[0], .{}));
    }
}

test "nesting: 100 deep is the most, in messages, groups, unknown groups and maps" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    for ([_]u8{ 0x4a, 0x62 }) |tag| {
        var bytes: []const u8 = "";
        for (1..100) |depth| {
            // child = {...}, or by_flag = { true: {...} }, which nests twice.
            bytes = if (tag == 0x4a)
                try std.mem.concat(arena, u8, &.{ &.{tag}, try len(arena, bytes.len), bytes })
            else blk: {
                const entry = try std.mem.concat(arena, u8, &.{ &.{0x12}, try len(arena, bytes.len), bytes });
                break :blk try std.mem.concat(arena, u8, &.{ &.{tag}, try len(arena, entry.len), entry });
            };
            const levels = if (tag == 0x4a) depth + 1 else 2 * depth + 1;
            if (pb.decode(Three.Main, arena, bytes, .{})) |msg| {
                try testing.expect(levels <= 100);
                _ = try pb.encodeAlloc(arena, msg);
            } else |err| {
                try testing.expectEqual(error.TooDeep, err);
                try testing.expect(levels > 100);
            }
        }
    }
    // Messages made in memory: the encoders stop at the same depth.
    for ([_]usize{ 100, 101 }) |levels| {
        const chain = try arena.alloc(Three.Main, levels);
        for (chain, 1..) |*m, i| m.* = .{ .child = if (i < levels) &chain[i] else null };
        if (levels == 100) {
            _ = try pb.decode(Three.Main, arena, try pb.encodeAlloc(arena, chain[0]), .{});
            _ = try pb.json.decode(Three.Main, arena, try pb.json.encodeAlloc(arena, chain[0], .{}), .{});
        } else {
            try testing.expectError(error.TooDeep, pb.encodeAlloc(arena, chain[0]));
            try testing.expectError(error.TooDeep, pb.json.encodeAlloc(arena, chain[0], .{}));
        }
    }
    const million: [1 << 20]u8 = @splat(0x0b); // start of group 1, again and again
    try testing.expectError(error.TooDeep, pb.decode(Three.Main, arena, @as([]const u8, &million)[0 .. 1 << 20], .{}));
    const open: [1 << 20]u8 = @splat('[');
    try testing.expectError(error.TooDeep, pb.json.decode(pb.google.@"struct".Value, arena, &open, .{}));
    try testing.expectError(error.TooDeep, pb.json.decode(Three.Main, arena, "{\"nope\":" ++ @as([]const u8, &open), .{ .ignore_unknown = true }));
}

fn len(arena: std.mem.Allocator, n: usize) ![]const u8 {
    const out = try arena.alloc(u8, pb.wire.varintLen(n));
    pb.wire.putVarint(out, n);
    return out;
}

test "memory: small input cannot take more than max_memory" {
    var counting: testing.FailingAllocator = .init(testing.allocator, .{});
    var state: std.heap.ArenaAllocator = .init(counting.allocator());
    defer state.deinit();
    // Two octets for each empty message in `children`.
    const bytes = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(bytes);
    for (bytes, 0..) |*b, i| b.* = if (i % 2 == 0) 0x52 else 0;
    try testing.expectError(error.MemoryLimit, pb.decode(Three.Main, state.allocator(), bytes, .{ .max_memory = 1 << 20 }));
    try testing.expect(counting.allocated_bytes < 4 << 20);
    @memset(bytes, ' ');
    @memcpy(bytes[0..13], "{\"children\":[");
    var i: usize = 13;
    while (i + 3 < bytes.len) : (i += 3) @memcpy(bytes[i..][0..3], "{},");
    try testing.expectError(error.MemoryLimit, pb.json.decode(Three.Main, state.allocator(), bytes, .{ .max_memory = 1 << 20 }));
    try testing.expect(counting.allocated_bytes < 8 << 20);
}

/// Counts what is asked of an arena, which never gives anything back.
const Counter = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    asked: usize = 0,

    fn allocator(c: *Counter) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = std.mem.Allocator.noFree } };
    }

    fn alloc(p: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counter = @ptrCast(@alignCast(p));
        c.asked += n;
        return c.arena.allocator().rawAlloc(n, a, ra);
    }

    fn expectAtMost(c: *Counter, max: usize) !void {
        defer c.arena.deinit();
        try testing.expect(c.asked <= max);
        // The arena takes memory in blocks that grow by half.
        try testing.expect(c.arena.queryCapacity() <= 3 * max);
    }
};

test "memory: max_memory holds for all that the arena is asked for" {
    const max = 1 << 20;
    const long = try testing.allocator.alloc(u8, max / 8);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    const Any = pb.google.any.Any;
    for ([_]usize{ 1, 10, 40, 90 }) |levels| {
        // JSON to binary: Any in Any, with an escape in the long string.
        var text: std.ArrayList(u8) = .empty;
        for (0..levels) |_| try text.appendSlice(arena, "{\"@type\":\"a/google.protobuf.Any\",\"value\":");
        try text.appendSlice(arena, "{\"@type\":\"a/google.protobuf.StringValue\",\"value\":\"\\n");
        try text.appendSlice(arena, long);
        try text.appendSlice(arena, "\"}");
        try text.appendNTimes(arena, '}', levels);
        var c: Counter = .{};
        const read = pb.json.decode(Any, c.allocator(), text.items, .{ .max_memory = max });
        try c.expectAtMost(max);
        if (levels == 1) _ = try read else try testing.expectError(error.MemoryLimit, read);

        // Binary to JSON.
        var bytes: []const u8 = try pb.encodeAlloc(arena, pb.google.wrappers.StringValue{ .value = long });
        var name: []const u8 = "a/google.protobuf.StringValue";
        for (0..levels) |_| {
            bytes = try pb.encodeAlloc(arena, Any{ .type_url = name, .value = bytes });
            name = "a/google.protobuf.Any";
        }
        c = .{};
        const written = pb.json.encodeAlloc(arena, Any{ .type_url = name, .value = bytes }, .{ .max_memory = 1024 * levels });
        if (written) |_| {} else |err| try testing.expectEqual(error.MemoryLimit, err);
        var out: std.Io.Writer.Discarding = .init(&.{});
        try pb.json.encode(c.allocator(), Any{ .type_url = name, .value = bytes }, &out.writer, .{ .max_memory = max });
        try c.expectAtMost(max);
    }
    // Members to skip, their names and strings with escapes.
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "{\"id\":1");
    for (0..64) |_| {
        try text.appendSlice(arena, ",\"no\":[{\"\\t\":\"\\n");
        try text.appendSlice(arena, long);
        try text.appendSlice(arena, "\"}]");
    }
    try text.appendSlice(arena, "}");
    var c: Counter = .{};
    _ = try pb.json.decode(Three.Main, c.allocator(), text.items, .{ .max_memory = 1024, .ignore_unknown = true });
    try c.expectAtMost(1024);
    // "@type" is found also when it is written with escapes, and bad escapes are found anywhere.
    const any = try pb.json.decode(Any, arena, "{\"value\":\"1s\",\"\\u0040type\":\"a/google.protobuf.Duration\"}", .{});
    try testing.expectEqualSlices(u8, &.{ 0x08, 1 }, any.value);
    for ([_][]const u8{ "\"\\q\":1", "\"n\":\"\\q\"", "\"n\":\"\\ud800\"", "\"n\":\"\\u12\"", "\"\\qxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\":1" }) |bad| {
        const whole = try std.fmt.allocPrint(arena, "{{\"@type\":\"a/google.protobuf.Duration\",\"value\":\"1s\",{s}}}", .{bad});
        try testing.expectError(error.Syntax, pb.json.decode(Any, arena, whole, .{ .ignore_unknown = true }));
    }
}

test "time: a map that arrives in many small parts" {
    // child = { counts: 20,000 entries }, then 20,000 times child = { counts: one more }.
    // Sorting after each part would be 20,000 sorts.
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    var out: std.ArrayList(u8) = .empty;
    for (0..40_000) |i| {
        var key: [8]u8 = undefined;
        _ = try std.fmt.bufPrint(&key, "{d:0>8}", .{i *% 7919 % 40_000});
        try out.appendSlice(arena, &.{ 0x4a, 14, 0x5a, 12, 0x0a, 8 });
        try out.appendSlice(arena, &key);
        try out.appendSlice(arena, &.{ 0x10, 1 });
    }
    const msg = try pb.decode(Three.Main, arena, out.items, .{});
    try testing.expectEqual(40_000, msg.child.?.counts.entries.len);
    try testing.expectEqual(1, msg.child.?.counts.get("00000005").?);
}

test "damaged goldens, with the input and all memory against unreadable pages" {
    if (!guard.supported) return error.SkipZigTest;
    try eachCase({}, struct {
        fn check(_: void, comptime T: type, arena: std.mem.Allocator, bytes: []const u8, text: []const u8) !void {
            var prng: std.Random.DefaultPrng = .init(bytes.len);
            const random = prng.random();
            const outside = guard.Place.end.allocator();
            for ([_][]const u8{ bytes, text }) |original| for (0..60) |i| {
                const n = if (i < original.len) original.len - i else random.uintLessThan(usize, original.len + 1);
                const input = try outside.alloc(u8, n);
                defer outside.free(input);
                @memcpy(input, original[0..n]);
                if (i > 20 and n > 0) for (0..1 + i % 3) |_| {
                    input[random.uintLessThan(usize, n)] = random.int(u8);
                };
                var state: std.heap.ArenaAllocator = .init(outside);
                defer state.deinit();
                _ = arena;
                try exercise(T, state.allocator(), input);
            };
        }
    }.check);
}

test "each allocation failing in turn" {
    try eachCase({}, struct {
        fn check(_: void, comptime T: type, _: std.mem.Allocator, bytes: []const u8, text: []const u8) !void {
            for (0..200) |i| {
                var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
                var state: std.heap.ArenaAllocator = .init(failing.allocator());
                defer state.deinit();
                const arena = state.allocator();
                run(T, arena, bytes, text) catch |err| {
                    try testing.expectEqual(error.OutOfMemory, err);
                    continue;
                };
                if (!failing.has_induced_failure) return;
            }
            return error.NeverRanOut;
        }
        fn run(comptime T: type, arena: std.mem.Allocator, bytes: []const u8, text: []const u8) !void {
            const a = try pb.decode(T, arena, bytes, .{});
            const b = try pb.json.decode(T, arena, text, .{ .registry = registry });
            _ = try pb.json.encodeAlloc(arena, a, .{ .registry = registry });
            _ = try pb.encodeAlloc(arena, b);
        }
    }.check);
}

test "JSON that is not JSON, and values that do not fit" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    const cases = [_]struct { []const u8, anyerror }{
        .{ "", error.Syntax },                                         .{ "{", error.Syntax },
        .{ "{}x", error.Syntax },                                      .{ "{\"id\":1,}", error.Syntax },
        .{ "{\"id\":01}", error.Syntax },                              .{ "{\"name\":\"a\nb\"}", error.Syntax },
        .{ "{\"name\":\"\\ud800\"}", error.Syntax },                   .{ "{\"name\":\"\\x41\"}", error.Syntax },
        .{ "{\"name\":\"\xff\"}", error.Syntax },                      .{ "[]", error.InvalidValue },
        .{ "{\"id\":2147483648}", error.InvalidValue },                .{ "{\"id\":0.5}", error.InvalidValue },
        .{ "{\"id\":\" 1\"}", error.InvalidValue },                    .{ "{\"id\":1e999999999999}", error.InvalidValue },
        .{ "{\"real\":1e400}", error.InvalidValue },                   .{ "{\"flag\":\"true\"}", error.InvalidValue },
        .{ "{\"nope\":1}", error.UnknownField },                       .{ "{\"id\":1,\"id\":1}", error.DuplicateField },
        .{ "{\"text\":\"a\",\"hue\":1}", error.DuplicateField },       .{ "{\"counts\":{\"a\":1,\"a\":2}}", error.DuplicateKey },
        .{ "{\"numbers\":[null]}", error.InvalidValue },               .{ "{\"raw\":\"A\"}", error.InvalidValue },
        .{ "{\"any\":{\"@type\":\"x/no.Such\"}}", error.UnknownType }, .{ "{\"at\":\"2025-02-29T00:00:00Z\"}", error.InvalidValue },
        .{ "{\"span\":\"1\"}", error.InvalidValue },                   .{ "{\"mask\":\"a_b\"}", error.InvalidValue },
    };
    for (cases) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try testing.expectError(c[1], pb.json.decode(Three.Main, arena, c[0], .{}));
    }
    // Whole numbers in other clothes, null, both alphabets.
    const m = try pb.json.decode(Three.Main, arena, "{\"id\":1.20e2,\"maybe\":null,\"fixed\":\"-10e-1\",\"raw\":\"_-8\",\"huge\":0e99999999999}", .{});
    try testing.expectEqual(120, m.id);
    try testing.expectEqual(-1, m.fixed);
    try testing.expectEqualSlices(u8, "\xff\xef", m.raw);
}

test "the ranges of Timestamp and Duration, as their .proto files give them" {
    var state: std.heap.ArenaAllocator = undefined;
    const arena = arenaOf(&state);
    defer state.deinit();
    for ([_][]const u8{
        "{\"at\":\"0001-01-01T00:59:59+01:00\"}", "{\"at\":\"9999-12-31T23:00:00-01:00\"}", "{\"at\":\"0000-01-01T00:00:00Z\"}",
        "{\"span\":\"315576000001s\"}",           "{\"span\":\"-315576000001s\"}",
    }) |text| try testing.expectError(error.InvalidValue, pb.json.decode(Three.Main, arena, text, .{}));
    const first = try pb.json.decode(Three.Main, arena, "{\"at\":\"0001-01-01T01:00:00+01:00\"}", .{});
    try testing.expectEqual(-62135596800, first.at.?.seconds);
    for ([_]i64{ -62135596801, 253402300800, std.math.minInt(i64), std.math.maxInt(i64) }) |s|
        try testing.expectError(error.InvalidValue, pb.json.encodeAlloc(arena, Three.Main{ .at = &.{ .seconds = s } }, .{}));
    for ([_]i64{ -315576000001, 315576000001, std.math.minInt(i64), std.math.maxInt(i64) }) |s|
        try testing.expectError(error.InvalidValue, pb.json.encodeAlloc(arena, Three.Main{ .span = &.{ .seconds = s } }, .{}));
}
