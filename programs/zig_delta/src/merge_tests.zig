const std = @import("std");
const text = @import("root.zig").text;
const vectors = @import("vectors");
const guard = @import("guard");
const testing = std.testing;

test "nothing to decide" {
    const gpa = testing.allocator;
    const base = "a\nb\nc\nd\ne\nf\ng\n";
    const ours = "A\nb\nc\nd\ne\nf\ng\n";
    const theirs = "a\nb\nc\nd\ne\nf\nG";
    for ([_][4][]const u8{
        .{ base, base, base, base },
        .{ base, ours, base, ours },
        .{ base, base, theirs, theirs },
        .{ base, ours, ours, ours },
        .{ base, ours, theirs, "A\nb\nc\nd\ne\nf\nG" },
        .{ "", "", "x", "x" },
        .{ "", "", "", "" },
        .{ base, "", base, "" },
        .{ base, "", "", "" },
    }) |c| {
        var r = try text.merge(gpa, c[0], c[1], c[2], .{});
        defer r.deinit(gpa);
        try testing.expectEqualStrings(c[3], r.text);
        try testing.expectEqual(0, r.conflicts);
    }
    try testing.expectError(error.Binary, text.merge(gpa, "a", "b", "\x00", .{}));
}

/// Reads the numbers and texts of vectors/merges.answers.
const Answers = struct {
    b: []const u8,

    fn number(a: *Answers) u32 {
        defer a.b = a.b[4..];
        return std.mem.readInt(u32, a.b[0..4], .little);
    }

    fn bytes(a: *Answers) []const u8 {
        const n = a.number();
        defer a.b = a.b[n..];
        return a.b[0..n];
    }
};

test "the answers of git merge-file" {
    var a: Answers = .{ .b = vectors.merges };
    var cases: usize = 0;
    while (a.b.len > 0) : (cases += 1) {
        const base = a.bytes();
        const ours = a.bytes();
        const theirs = a.bytes();
        for ([_]text.Options{
            .{},
            .{ .style = .diff3 },
            .{ .style = .zdiff3 },
            .{ .favor = .ours },
            .{ .favor = .theirs },
            .{ .favor = .both },
            .{ .marker_size = 3 },
        }) |way| {
            var o = way;
            o.ours = "ours";
            o.base = "base";
            o.theirs = "theirs";
            const conflicts = a.number();
            const want = a.bytes();
            var r = try text.merge(testing.allocator, base, ours, theirs, o);
            defer r.deinit(testing.allocator);
            try testing.expectEqualStrings(want, r.text);
            try testing.expectEqual(conflicts, r.conflicts);
        }
    }
    try testing.expectEqual(165, cases);
}

test "one side alone, both the same, and the sides swapped" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    for (0..400) |round| {
        var sides: [3]std.ArrayList(u8) = @splat(.empty);
        defer for (&sides) |*s| s.deinit(gpa);
        for (&sides) |*s| for (0..r.uintLessThan(usize, 14)) |i| {
            if (r.uintLessThan(u8, 4) > 0) try s.print(gpa, "line {d}\n", .{i}) else try s.append(gpa, "ab}\n"[r.uintLessThan(usize, 4)]);
        };
        // Copies without room behind them.
        const g = guard.Place.end.allocator();
        var t: [3][]u8 = undefined;
        for (&t, sides) |*x, s| x.* = try g.dupe(u8, s.items);
        defer for (t) |x| g.free(x);
        for ([_]text.Style{ .merge, .diff3, .zdiff3 }) |style| {
            const o: text.Options = .{ .style = style, .seed = round };
            for ([_][4][]const u8{ .{ t[0], t[1], t[0], t[1] }, .{ t[0], t[0], t[1], t[1] }, .{ t[0], t[1], t[1], t[1] } }) |c| {
                var got = try text.merge(gpa, c[0], c[1], c[2], o);
                defer got.deinit(gpa);
                try testing.expectEqualStrings(c[3], got.text);
                try testing.expectEqual(0, got.conflicts);
            }
        }
        var one = try text.merge(gpa, t[0], t[1], t[2], .{ .style = .diff3 });
        defer one.deinit(gpa);
        var two = try text.merge(gpa, t[0], t[2], t[1], .{ .style = .diff3 });
        defer two.deinit(gpa);
        try testing.expectEqual(one.conflicts, two.conflicts);
        if (one.conflicts == 0) try testing.expectEqualStrings(one.text, two.text);
    }
}

fn mergeOnce(gpa: std.mem.Allocator) !void {
    var r = try text.merge(gpa, "a\nb\nc\n", "a\nB\nc\nd\n", "a\nX\nc\n", .{});
    r.deinit(gpa);
}

test "no memory" {
    try testing.checkAllAllocationFailures(testing.allocator, mergeOnce, .{});
}
