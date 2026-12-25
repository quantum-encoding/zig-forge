//! Recorded results of GNU patch, the hunk formats as the GNU diffutils manual shows
//! them, and what must hold for any bytes.

const std = @import("std");
const patch = @import("patch.zig");
const Text = @import("zdiff").Text;
const testing = std.testing;

const Result = struct { text: []const u8, failed: usize, hunks: usize };

/// Apply every hunk to one text, as `patch -f FILE` does.
fn applyTo(a: std.mem.Allocator, old: []const u8, bytes: []const u8, fuzz: usize) !Result {
    var parser: patch.Parser = .init(a, try .init(a, bytes));
    var r: Result = .{ .text = old, .failed = 0, .hunks = 0 };
    while (try parser.nextFile()) |_| {
        var x: patch.apply.Applier = .init(a, try .init(a, r.text), .{});
        while (try parser.nextHunk()) |h| {
            r.hunks += 1;
            const around = h.context();
            const place = for (0..@min(fuzz, @max(around[0], around[1])) + 1) |f| {
                if (try x.find(h, f)) |p| break p;
            } else {
                r.failed += 1;
                continue;
            };
            try x.change(h, place);
        }
        r.text = try x.finish();
    }
    return r;
}

test "the results of GNU patch 2.8 on 120 patches" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const all = @embedFile("testdata/gnu-patch.txt");
    var i = std.mem.indexOfScalar(u8, all, '\n').? + 1;
    var n: usize = 0;
    while (i < all.len) : (n += 1) {
        _ = arena.reset(.retain_capacity);
        const end = std.mem.indexOfScalarPos(u8, all, i, '\n').?;
        var f = std.mem.tokenizeScalar(u8, all[i..end], ' ');
        try testing.expectEqualStrings("CASE", f.next().?);
        const status = try std.fmt.parseInt(u8, f.next().?, 10);
        var texts: [3][]const u8 = undefined;
        i = end + 1;
        for (&texts) |*t| {
            const len = try std.fmt.parseInt(usize, f.next().?, 10);
            t.* = all[i..][0..len];
            i += len;
        }
        const got = try applyTo(arena.allocator(), texts[0], texts[1], 2);
        errdefer std.debug.print("case {d}, patch:\n{s}\n", .{ n, texts[1] });
        try testing.expectEqualStrings(texts[2], got.text);
        try testing.expectEqual(status == 1, got.failed > 0);
    }
    try testing.expectEqual(120, n);
}

// https://www.gnu.org/software/diffutils/manual/ , "Two Sample Input Files" and the
// examples of each format; from diffutils-3.12.tar.xz, doc/diffutils.texi, SHA-256
// 382eda6c07353cccfaa04c976d11c58b54e4905a2e4162850a0f1bbf2589f15d.
const lao = "The Way that can be told of is not the eternal Way;\nThe name that can be named is not the eternal name.\n" ++
    "The Nameless is the origin of Heaven and Earth;\nThe Named is the mother of all things.\n" ++ middle;
const tzu = "The Nameless is the origin of Heaven and Earth;\nThe named is the mother of all things.\n\n" ++ middle ++
    "They both may be called deep and profound.\nDeeper and more profound,\nThe door of all subtleties!\n";
const middle = "Therefore let there always be non-being,\n  so we may see their subtlety,\nAnd let there always be being,\n" ++
    "  so we may see their outcome.\nThe two are the same,\nBut after they are produced,\n  they have different names.\n";
const context_example =
    \\*** lao 2002-02-21 23:30:39.942229878 -0800
    \\--- tzu 2002-02-21 23:30:50.442260588 -0800
    \\***************
    \\*** 1,7 ****
    \\- The Way that can be told of is not the eternal Way;
    \\- The name that can be named is not the eternal name.
    \\  The Nameless is the origin of Heaven and Earth;
    \\! The Named is the mother of all things.
    \\  Therefore let there always be non-being,
    \\    so we may see their subtlety,
    \\  And let there always be being,
    \\--- 1,6 ----
    \\  The Nameless is the origin of Heaven and Earth;
    \\! The named is the mother of all things.
    \\! 
    \\  Therefore let there always be non-being,
    \\    so we may see their subtlety,
    \\  And let there always be being,
    \\***************
    \\*** 9,11 ****
    \\--- 8,13 ----
    \\  The two are the same,
    \\  But after they are produced,
    \\    they have different names.
    \\+ They both may be called deep and profound.
    \\+ Deeper and more profound,
    \\+ The door of all subtleties!
    \\
;
const normal_example =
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
;

test "manual: a context and a normal diff, forwards and backwards" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ context_example, normal_example }) |example| {
        const r = try applyTo(a, lao, example, 0);
        try testing.expectEqualStrings(tzu, r.text);
        try testing.expectEqual(0, r.failed);
        var parser: patch.Parser = .init(a, try .init(a, example));
        _ = try parser.nextFile();
        var x: patch.apply.Applier = .init(a, try .init(a, tzu), .{});
        while (try parser.nextHunk()) |h| {
            const back = try h.reversed(a);
            try x.change(back, (try x.find(back, 0)).?);
        }
        try testing.expectEqualStrings(lao, try x.finish());
    }
}

test "manual: a rejected hunk is written as it came" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parser: patch.Parser = .init(a, try .init(a, context_example));
    _ = try parser.nextFile();
    const h = (try parser.nextHunk()).?;
    var w: std.Io.Writer.Allocating = .init(a);
    try patch.reject.context(&w.writer, h, 0);
    const start = std.mem.indexOf(u8, context_example, "\n***************\n").? + 1;
    const end = std.mem.indexOfPos(u8, context_example, start + 1, "\n***************\n").? + 1;
    try testing.expectEqualStrings(context_example[start..end], w.written());
}

fn header(a: std.mem.Allocator, bytes: []const u8) !patch.File {
    var parser: patch.Parser = .init(a, try .init(a, bytes));
    return ((try parser.nextFile()) orelse return error.NothingFound).*;
}

// Header lines as git writes them: https://git-scm.com/docs/diff-format , "Generating
// patch text with -p". The rename is the example of GNU patch's own test copy-rename.
test "git: rename, modes, new and deleted files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const moved = try header(a, "diff --git a/f b/h\nrename from f\nrename to h\nindex 3367afd..3e75765 100644\n--- a/f\n+++ b/h\n@@ -1 +1 @@\n-old\n+new\n");
    try testing.expectEqual(.rename, moved.git.?.move);
    try testing.expectEqualStrings("a/f", moved.names[0].?.path);
    const only_moved = try header(a, "diff --git a/f a/h\nrename from f\nrename to h\n");
    try testing.expectEqualStrings("h", only_moved.names[1].?.path);
    try testing.expect(only_moved.names[1].?.bare);
    const mode = try header(a, "diff --git a/x y b/x y\nold mode 100644\nnew mode 100755\n");
    try testing.expectEqualDeep([2]?u32{ 0o100644, 0o100755 }, mode.git.?.modes);
    try testing.expectEqualStrings("b/x y", mode.names[1].?.path);
    const made = try header(a, "diff --git a/f b/f\nnew file mode 100644\nindex 0000000..e69de29\n");
    try testing.expectEqualDeep([2]patch.Absent{ .yes, .maybe }, made.absent);
    const gone = try header(a, "diff --git \"a/t\\tb\" \"b/t\\tb\"\ndeleted file mode 100644\nindex e69de29..0000000\n");
    try testing.expectEqualDeep([2]patch.Absent{ .maybe, .yes }, gone.absent);
    try testing.expectEqualStrings("a/t\tb", gone.names[0].?.path);
}

test "names: tabs, quotes, blanks, and a time at the epoch in any zone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct { []const u8, []const u8, patch.Absent };
    for ([_]T{
        .{ "a/f\t2026-01-02 03:04:05.000000000 +0000", "a/f", .no },
        .{ "a b/c d\t2026-01-02 03:04:05 +0000", "a b/c d", .no },
        .{ "f 2026-01-02 03:04:05", "f", .no },
        .{ "\"q\\\"\\303\\251\\n\"\tx", "q\"\xc3\xa9\n", .no },
        .{ "f\t1970-01-01 00:00:00.000000000 +0000", "f", .yes },
        .{ "f\t1970-01-01 01:00:00.000000000 +0100", "f", .yes },
        .{ "f\t1969-12-31 16:00:00.000000000 -0800", "f", .yes },
        .{ "f\t1970-01-01 01:00:00.000000000 +0000", "f", .maybe },
        .{ "f\tThu Jan  1 00:00:00 1970", "f", .yes },
        .{ "/dev/null", "/dev/null", .yes },
    }) |t| {
        const f = try header(a, try std.fmt.allocPrint(a, "--- {s}\n+++ g\n@@ -0,0 +1 @@\n+x\n", .{t[0]}));
        try testing.expectEqualStrings(t[1], f.names[0].?.path);
        try testing.expectEqual(if (t[2] == .no) .maybe else t[2], f.absent[0]);
    }
    // No file name holds a NUL, however it is written.
    try testing.expectEqual(null, (try header(a, "--- \"f\\000g\"\n+++ g\n@@ -0,0 +1 @@\n+x\n")).names[0]);
    try testing.expectError(error.BadPatch, header(a, "--- f\x00g\n+++ g\n@@ -0,0 +1 @@\n+x\n"));
}

test "malformed hunks are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct { []const u8, patch.Problem.Kind, usize };
    for ([_]T{
        .{ "@@ -1,2 +1 @@\n x\n*\n", .malformed, 3 },
        .{ "@@ -1 +1 @@\n x\n", .malformed, 2 },
        .{ "@@ -1,9 +1,9 @@\n-x\n+y\n", .unexpected_end, 3 },
        .{ "@@ -1,2 +1,2 @@\n-x\n-y\n-z\n", .malformed, 4 },
        .{ "@@ -99999999999999999999999 +1 @@\n-x\n", .malformed, 1 },
        .{ "@@ -1 1 @@\n-x\n", .malformed, 1 },
        .{ "***************\n*** 1,2 ****\n  a\n! b\n--- 1,2 ----\n  c\n! d\n", .mangled, 2 },
        .{ "***************\n*** 1,2 ****\n--- 1,9 ----\n  c\n+ d\n  e\n", .unexpected_end, 6 },
        .{ "3c3\n< x\n> y\n", .malformed, 3 },
        .{ "3,4d2\n< x\n", .unexpected_end, 2 },
    }) |t| {
        var parser: patch.Parser = .init(a, try .init(a, t[0]));
        const e = blk: {
            _ = parser.nextFile() catch |e| break :blk e;
            while (parser.nextHunk() catch |e| break :blk e) |_| {}
            std.debug.print("accepted: {s}\n", .{t[0]});
            return error.Accepted;
        };
        try testing.expectEqual(error.BadPatch, e);
        try testing.expectEqual(t[1], parser.problem.kind);
        try testing.expectEqual(t[2], parser.problem.line);
    }
}

test "a hunk with less context belongs at the start or the end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The two cases of GNU patch's test asymmetric-hunks.
    const p = "--- a\n+++ a\n@@ -1,3 +1,4 @@\n 2\n+2a\n 3\n 4\n";
    try testing.expectEqual(1, (try applyTo(a, "1\n2\n3\n4\n5\n", p, 0)).failed);
    try testing.expectEqualStrings("1\n2\n2a\n3\n4\n5\n", (try applyTo(a, "1\n2\n3\n4\n5\n", p, 1)).text);
    try testing.expectEqualStrings("2\n2a\n3\n4\n5\n", (try applyTo(a, "2\n3\n4\n5\n", p, 0)).text);
}

// What GNU patch 2.8 does with these; the first is its own test false-match.
test "the place nearest to the expected one, never before an earlier hunk" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const twice = "--- a\n+++ a\n@@ -1,6 +1,7 @@\n 1\n 2\n 3\n+a\n 4\n 5\n 6\n@@ -7,6 +8,7 @@\n 1\n 2\n 3\n+a\n 4\n 5\n 6\n";
    const r = try applyTo(a, "x\nx\nx\nx\nx\nx\n1\n2\n3\n4\n5\n6\n", twice, 2);
    try testing.expectEqual(1, r.failed);
    try testing.expectEqualStrings("x\nx\nx\nx\nx\nx\n1\n2\n3\na\n4\n5\n6\n", r.text);
    const T = struct { []const u8, []const u8, []const u8 };
    for ([_]T{
        // As near before as after: after.
        .{ "x\nm\nx\nx\nx\nm\nx\n", "@@ -4 +4 @@\n-m\n+M\n", "x\nm\nx\nx\nx\nM\nx\n" },
        .{ "x\nm\nx\nx\nx\nx\nx\nx\n", "@@ -6 +6 @@\n-m\n+M\n", "x\nM\nx\nx\nx\nx\nx\nx\n" },
        .{ "x\nm\nx\nm\nx\nx\nx\nx\n", "@@ -7 +7,2 @@\n-m\n+M\n+N\n", "x\nm\nx\nM\nN\nx\nx\nx\nx\n" },
    }) |t| try testing.expectEqualStrings(t[2], (try applyTo(a, t[0], t[1], 2)).text);
    // Two places before, of which only the farther one has the context.
    try testing.expectEqualStrings("k\nM\nk\nz\nm\nz\nk\nz\n", (try applyTo(a, "k\nm\nk\nz\nm\nz\nk\nz\n", "@@ -6,3 +6,3 @@\n k\n-m\n+M\n k\n", 0)).text);
}

test "an undone hunk deletes before it adds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parser: patch.Parser = .init(a, try .init(a, "--- f\n+++ f\n@@ -3 +4 @@\n-x\n+y\n"));
    _ = try parser.nextFile();
    var w: std.Io.Writer.Allocating = .init(a);
    try patch.reject.unified(&w.writer, try (try parser.nextHunk()).?.reversed(a), 0);
    try testing.expectEqualStrings("@@ -4 +3 @@\n-y\n+x\n", w.written());
}

test "blanks can be ignored" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parser: patch.Parser = .init(a, try .init(a, "--- f\n+++ f\n@@ -1,3 +1,3 @@\n a b\n-c\n+d\n e\n"));
    _ = try parser.nextFile();
    const h = (try parser.nextHunk()).?;
    const old: Text = try .init(a, "x\na \t  b\nc  \ne\t\n");
    var strict: patch.apply.Applier = .init(a, old, .{});
    try testing.expectEqual(null, try strict.find(h, 0));
    var loose: patch.apply.Applier = .init(a, old, .{ .loose_blanks = true });
    // Lines that stay are those of the file.
    try loose.change(h, (try loose.find(h, 0)).?);
    try testing.expectEqualStrings("x\na \t  b\nd\ne\t\n", try loose.finish());
}

test "searching is limited" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parser: patch.Parser = .init(a, try .init(a, "--- f\n+++ f\n@@ -1,5 +1,5 @@\n a\n a\n-b\n+c\n a\n a\n"));
    _ = try parser.nextFile();
    const h = (try parser.nextHunk()).?;
    const lines = try a.alloc(u8, 20000);
    for (lines, 0..) |*c, i| c.* = "b\na\n"[i % 4];
    var x: patch.apply.Applier = .init(a, try .init(a, lines), .{ .work = 1000 });
    try testing.expectError(error.TooMuchWork, x.find(h, 0));
}

test "any bytes are parsed or refused, and what applies stays in bounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    const pieces = [_][]const u8{
        "--- a/f\n",         "+++ b/f\n",       "*** a/f\n",      "@@ -1,2 +1,2 @@\n", "@@ -0,0 +1 @@ x\n",    "@@ -2 +1,0 @@\n",
        "***************\n", "*** 1,2 ****\n",  "--- 1,2 ----\n", "*** 0 ****\n",      "--- 3 ----\n",         "1,2c3\n",
        "0a1\n",             "2d1\n",           "< a\n",          "> b\n",             "---\n",                " a\n",
        "-a\n",              "+b\n",            "! c\n",          "  a\n",             "- a\n",                "+ b\n",
        "\n",                "\\ No newline\n", "\t",             "\r\n",              "diff --git a/f b/f\n", "rename from f\n",
        "rename to \"g\n",   "index 0..1\n",    "new mode 9\n",   "Index: x\n",        "a",                    "\"\\",
        "-",                 " ",               "9999999999999",  ",",                 "GIT binary patch\n",   "old mode 120000\n",
    };
    for (0..60000) |_| {
        _ = arena.reset(.retain_capacity);
        var bytes: std.ArrayListUnmanaged(u8) = .empty;
        for (0..r.uintLessThan(usize, 14)) |_| try bytes.appendSlice(a, pieces[r.uintLessThan(usize, pieces.len)]);
        if (bytes.items.len > 0 and r.uintLessThan(u8, 4) == 0) bytes.items[r.uintLessThan(usize, bytes.items.len)] = r.int(u8);
        var parser: patch.Parser = .init(a, try .init(a, bytes.items));
        var x: patch.apply.Applier = .init(a, try .init(a, "a\nb\na\nc"), .{ .loose_blanks = r.boolean() });
        file: while (parser.nextFile() catch |e| if (e == error.BadPatch) null else return e) |_| {
            while (parser.nextHunk() catch |e| if (e == error.BadPatch) break :file else return e) |h0| {
                const h = if (r.boolean()) try h0.reversed(a) else h0;
                var n: [2]usize = .{ 0, 0 };
                for (h.lines) |l| {
                    n[0] += @intFromBool(l.op != .add);
                    n[1] += @intFromBool(l.op != .delete);
                }
                try testing.expectEqual(h.old_count, n[0]);
                try testing.expectEqual(h.new_count, n[1]);
                if (try x.find(h, r.uintLessThan(usize, 4))) |p| {
                    try testing.expect(p.line >= 1 and p.line <= x.text.count() + 1);
                    try x.change(h, p);
                }
                var w: std.Io.Writer.Allocating = .init(a);
                try patch.reject.unified(&w.writer, h, x.growth);
                try patch.reject.context(&w.writer, h, x.growth);
            }
        }
        _ = try x.finish();
    }
}
