//! Answers from outside: the examples of the GNU diffutils manual, recorded results of
//! GNU diff, and the example of Myers' paper. Then what must hold for any input.

const std = @import("std");
const diff = @import("diff.zig");
const render = diff.render;
const testing = std.testing;

fn output(a: std.mem.Allocator, x: []const u8, y: []const u8, o: diff.Options, r: render.Options) ![]const u8 {
    const p: diff.Text = try .init(a, x);
    const q: diff.Text = try .init(a, y);
    var w: std.Io.Writer.Allocating = .init(a);
    _ = try render.write(&w.writer, p, q, try diff.compare(a, p, q, o), .{ .a = "a", .b = "b" }, r);
    return w.written();
}

// ── The manual ──────────────────────────────────────────────────────────────
// https://www.gnu.org/software/diffutils/manual/ , "Two Sample Input Files" and the
// examples of each format; diffutils-3.12.tar.xz, doc/diffutils.texi, SHA-256
// 382eda6c07353cccfaa04c976d11c58b54e4905a2e4162850a0f1bbf2589f15d.

const lao =
    \\The Way that can be told of is not the eternal Way;
    \\The name that can be named is not the eternal name.
    \\The Nameless is the origin of Heaven and Earth;
    \\The Named is the mother of all things.
    \\Therefore let there always be non-being,
    \\  so we may see their subtlety,
    \\And let there always be being,
    \\  so we may see their outcome.
    \\The two are the same,
    \\But after they are produced,
    \\  they have different names.
    \\
;
const tzu =
    \\The Nameless is the origin of Heaven and Earth;
    \\The named is the mother of all things.
    \\
    \\Therefore let there always be non-being,
    \\  so we may see their subtlety,
    \\And let there always be being,
    \\  so we may see their outcome.
    \\The two are the same,
    \\But after they are produced,
    \\  they have different names.
    \\They both may be called deep and profound.
    \\Deeper and more profound,
    \\The door of all subtleties!
    \\
;

test "manual: normal format" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\1,2d0
        \\< The Way that can be told of is not the eternal Way;
        \\< The name that can be named is not the eternal name.
        \\4c2,3
        \\< The Named is the mother of all things.
        \\---
        \\> The named is the mother of all things.
        \\> 
        \\11a11,13
        \\> They both may be called deep and profound.
        \\> Deeper and more profound,
        \\> The door of all subtleties!
        \\
    , try output(arena.allocator(), lao, tzu, .{}, .{}));
}

test "manual: unified format" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\--- a
        \\+++ b
        \\@@ -1,7 +1,6 @@
        \\-The Way that can be told of is not the eternal Way;
        \\-The name that can be named is not the eternal name.
        \\ The Nameless is the origin of Heaven and Earth;
        \\-The Named is the mother of all things.
        \\+The named is the mother of all things.
        \\+
        \\ Therefore let there always be non-being,
        \\   so we may see their subtlety,
        \\ And let there always be being,
        \\@@ -9,3 +8,6 @@
        \\ The two are the same,
        \\ But after they are produced,
        \\   they have different names.
        \\+They both may be called deep and profound.
        \\+Deeper and more profound,
        \\+The door of all subtleties!
        \\
    , try output(arena.allocator(), lao, tzu, .{ .horizon = 3 }, .{ .style = .unified }));
}

test "manual: context format with one line of context" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\*** a
        \\--- b
        \\***************
        \\*** 1,5 ****
        \\- The Way that can be told of is not the eternal Way;
        \\- The name that can be named is not the eternal name.
        \\  The Nameless is the origin of Heaven and Earth;
        \\! The Named is the mother of all things.
        \\  Therefore let there always be non-being,
        \\--- 1,4 ----
        \\  The Nameless is the origin of Heaven and Earth;
        \\! The named is the mother of all things.
        \\! 
        \\  Therefore let there always be non-being,
        \\***************
        \\*** 11 ****
        \\--- 10,13 ----
        \\    they have different names.
        \\+ They both may be called deep and profound.
        \\+ Deeper and more profound,
        \\+ The door of all subtleties!
        \\
    , try output(arena.allocator(), lao, tzu, .{ .horizon = 1 }, .{ .style = .context, .context = 1 }));
}

test "Myers 1986, figure 1: ABCABBA becomes CBABAC in five steps" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x: diff.Text = try .init(a, "A\nB\nC\nA\nB\nB\nA\n");
    const y: diff.Text = try .init(a, "C\nB\nA\nB\nA\nC\n");
    var steps: usize = 0;
    for (try diff.compare(a, x, y, .{ .minimal = true })) |c| steps += c.deleted + c.inserted;
    try testing.expectEqual(5, steps);
}

// What GNU diff 3.12 prints for these in the C locale.

test "a tab reaches the next multiple of eight columns" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const same = "a       X\n"; // seven spaces
    try testing.expectEqualStrings("", try output(a, "a\tX\n", same, .{ .space = .tabs }, .{}));
    for ([_][]const u8{ "a      X\n", "a        X\n" }) |other|
        try testing.expect((try output(a, "a\tX\n", other, .{ .space = .tabs }, .{})).len > 0);
}

test "the function in a hunk's header is cut to 40 bytes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = "int a_function_with_a_name_that_is_longer_than_forty_bytes(void)\n{\n1\n2\n3\n4\n";
    try testing.expectEqualStrings(
        \\--- a
        \\+++ b
        \\@@ -6,2 +6,2 @@ int a_function_with_a_name_that_is_longe
        \\ 4
        \\-5
        \\+6
        \\
    , try output(arena.allocator(), text ++ "5\n", text ++ "6\n", .{ .horizon = 1 }, .{
        .style = .unified,
        .context = 1,
        .section = .{ .ctx = undefined, .call = sectionLine },
    }));
}

// ── Recorded results of GNU diff ────────────────────────────────────────────

/// The same numbers and texts as in tools/gen_vectors.py.
const Random = struct {
    x: u64,

    fn below(r: *Random, n: u64) u64 {
        r.x = r.x *% 6364136223846793005 +% 1442695040888963407;
        return (r.x >> 33) % n;
    }
};

fn makeLine(a: std.mem.Allocator, r: *Random, kinds: u64) ![]const u8 {
    if (kinds > 100000) {
        if (r.below(100) < 35) return "}";
        if (r.below(3) != 0) return std.fmt.allocPrint(a, "only {d}", .{r.below(1000000)});
        return std.fmt.allocPrint(a, "{d}", .{r.below(kinds - 100000)});
    }
    const k = r.below(kinds);
    if (k % 7 == 0) return "  "[0..@intCast(k % 3)];
    return switch (k % 4) {
        0 => std.fmt.allocPrint(a, "{d}", .{k}),
        1 => std.fmt.allocPrint(a, "\tf{d}();", .{k}),
        2 => std.fmt.allocPrint(a, "  X{d} ", .{k}),
        else => std.fmt.allocPrint(a, "x{d}\t y", .{k}),
    };
}

fn makeTexts(a: std.mem.Allocator, seed: u64, n: usize, kinds: u64, percent: u64) ![2][]const u8 {
    var r: Random = .{ .x = seed };
    const x = try a.alloc([]const u8, n);
    for (x) |*l| l.* = try makeLine(a, &r, kinds);
    var y: std.ArrayListUnmanaged([]const u8) = .empty;
    for (x) |l| {
        if (r.below(100) >= percent) {
            try y.append(a, l);
            continue;
        }
        switch (r.below(4)) {
            0 => try y.append(a, try makeLine(a, &r, kinds)),
            1 => {
                try y.append(a, l);
                try y.append(a, try makeLine(a, &r, kinds));
            },
            2 => {
                const s = try std.fmt.allocPrint(a, " {s} ", .{l});
                for (s) |*c| c.* = if (std.ascii.isUpper(c.*)) std.ascii.toLower(c.*) else std.ascii.toUpper(c.*);
                try y.append(a, s);
            },
            else => {},
        }
    }
    var out: [2][]const u8 = undefined;
    for (&out, [2][]const []const u8{ x, y.items }) |*o, lines| {
        const end: []const u8 = if (r.below(5) == 0) "" else "\n";
        o.* = if (lines.len == 0) "" else try std.mem.concat(a, u8, &.{ try std.mem.join(a, "\n", lines), end });
    }
    return out;
}

fn sectionLine(_: *anyopaque, l: []const u8) bool {
    return l.len > 0 and (std.ascii.isAlphabetic(l[0]) or l[0] == '_' or l[0] == '$');
}

test "the results of GNU diff 3.12 on 208 generated pairs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines = std.mem.tokenizeScalar(u8, @embedFile("testdata/gnu-diff.txt"), '\n');
    var n: usize = 0;
    while (lines.next()) |l| {
        if (l[0] == '#') continue;
        _ = arena.reset(.retain_capacity);
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        var numbers: [4]u64 = undefined;
        for (&numbers) |*x| x.* = try std.fmt.parseInt(u64, f.next().?, 10);
        var o: diff.Options = .{ .seed = numbers[0] };
        var r: render.Options = .{};
        var it = std.mem.splitScalar(u8, f.next().?, ',');
        while (it.next()) |x| switch (x[0]) {
            '-' => {},
            'u' => r.style = .unified,
            'c' => r.style = .context,
            'U', 'C' => {
                r.style = if (x[0] == 'U') .unified else .context;
                r.context = x[1] - '0';
            },
            'd' => o.minimal = true,
            'H' => o.speed_large = true,
            'i' => o.ignore_case = true,
            'b' => o.space = .amount,
            'w' => o.space = .all,
            'Z' => o.space = .trailing,
            'E' => o.space = .tabs,
            'B' => o.ignore_blank = true,
            'T' => r.initial_tab = true,
            't' => r.expand = 8,
            'p' => r.section = .{ .ctx = undefined, .call = sectionLine },
            else => return error.UnknownOption,
        };
        if (r.style != .normal) o.horizon = r.context;
        const t = try makeTexts(a, numbers[0], @intCast(numbers[1]), numbers[2], numbers[3]);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(try output(a, t[0], t[1], o, r), &hash, .{});
        testing.expectEqualStrings(f.next().?, &std.fmt.bytesToHex(hash, .lower)) catch |e| {
            std.debug.print("vector: {s}\n", .{l});
            return e;
        };
        n += 1;
    }
    try testing.expectEqual(208, n);
}

// ── What must always hold ───────────────────────────────────────────────────

fn apply(a: std.mem.Allocator, x: diff.Text, y: diff.Text, changes: []const diff.Change) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    for (changes) |c| {
        try testing.expect(c.a >= i and c.deleted + c.inserted > 0);
        while (i < c.a) : (i += 1) try out.appendSlice(a, x.line(i));
        i += c.deleted;
        for (c.b..c.b + c.inserted) |j| try out.appendSlice(a, y.line(j));
    }
    while (i < x.count()) : (i += 1) try out.appendSlice(a, x.line(i));
    return out.items;
}

test "the changes give the second text, for any bytes, and however little work is allowed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..6000) |round| {
        _ = arena.reset(.retain_capacity);
        const alphabet = ([_][]const u8{ "a\n", "ab\n\n", " \t\r\na", "\xc3\xa9\xff\n\x00 A" })[r.uintLessThan(usize, 4)];
        var bytes: [2][]u8 = undefined;
        for (&bytes) |*b| {
            b.* = try a.alloc(u8, r.uintLessThan(usize, if (round % 50 == 0) 6000 else 60));
            for (b.*) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        }
        const x: diff.Text = try .init(a, bytes[0]);
        const y: diff.Text = try .init(a, bytes[1]);
        var o: diff.Options = .{
            .work = r.uintLessThan(u64, 3000),
            .horizon = r.uintLessThan(usize, 5),
            .speed_large = r.boolean(),
            .minimal = round % 50 != 0 and r.boolean(),
            .seed = r.int(u64),
        };
        try testing.expectEqualStrings(bytes[1], try apply(a, x, y, try diff.compare(a, x, y, o)));
        // With parts ignored the result only has to be possible: same length, no crash.
        o.space = r.enumValue(diff.Space);
        o.ignore_case = r.boolean();
        o.ignore_blank = r.boolean();
        o.tab = r.intRangeAtMost(u32, 1, 9);
        o.chars.utf8 = r.boolean();
        const changes = try diff.compare(a, x, y, o);
        var lines = x.count();
        for (changes) |c| lines = lines + c.inserted - c.deleted;
        try testing.expectEqual(y.count(), lines);
        for ([_]render.Style{ .normal, .context, .unified }) |style| {
            var w: std.Io.Writer.Allocating = .init(a);
            _ = try render.write(&w.writer, x, y, changes, .{ .a = "a", .b = "b" }, .{
                .style = style,
                .context = r.uintLessThan(usize, 4),
                .expand = if (r.boolean()) o.tab else null,
                .chars = o.chars,
                .palette = if (r.boolean()) .{} else null,
            });
        }
    }
}

test "random texts stay cheap" {
    // 60000 lines of two kinds, which the plain method would need about 10^9 steps for.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(2);
    var bytes: [2][120000]u8 = undefined;
    for (&bytes) |*b| for (b, 0..) |*c, i| {
        c.* = if (i % 2 == 1) '\n' else if (prng.random().boolean()) 'a' else 'b';
    };
    const x: diff.Text = try .init(a, &bytes[0]);
    const y: diff.Text = try .init(a, &bytes[1]);
    var taken: u64 = 0;
    const changes = try diff.compare(a, x, y, .{ .work = 1 << 20, .steps = &taken });
    try testing.expect(taken < 1 << 23);
    try testing.expectEqualStrings(&bytes[1], try apply(a, x, y, changes));
    // Still a useful answer: far less than everything changed.
    var steps: usize = 0;
    for (changes) |c| steps += c.deleted + c.inserted;
    try testing.expect(steps < 60000);
}

test "no memory is left behind when it runs out" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator) !void {
            const starts = [_]usize{ 0, 2, 4, 6 };
            const x: diff.Text = .{ .bytes = "a\nb\nc\n", .starts = &starts };
            const y: diff.Text = .{ .bytes = "b\nx\nc\n", .starts = &starts };
            gpa.free(try diff.compare(gpa, x, y, .{ .ignore_case = true }));
        }
    }.f, .{});
}
