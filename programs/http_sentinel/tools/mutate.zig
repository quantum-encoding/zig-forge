// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Mutation replay: proves each regression test and external anchor bites.
//!
//!   zig run tools/mutate.zig -- <zig> <cache-dir> [record.md] [id-prefix | file.json]
//!
//! Run from programs/http_sentinel. For every entry in tests/mutations/*.json
//! the tool applies the recorded edit (each `find` must occur exactly once),
//! runs `<zig> build unit -Dtest-filter=<expect>` on the test root that holds
//! the test (or the entry's `step`, whole), and restores the file. A test that
//! hangs is stopped after two minutes and counts as failed. A mutation counts only when
//! the build fails AND its output names the expected test; a compile error or
//! an unrelated failure does not. Finally the clean tree must pass. The result
//! table is written to `record.md` (default MUTATIONS.md).
//!
//! Entry shape: {"id","finding","expect", "file","find","replace"} or
//! {"id","finding","expect","edits":[{"file","find","replace"},…]}.

const std = @import("std");

const Edit = struct { file: []const u8, find: []const u8, replace: []const u8 };

const Entry = struct {
    id: []const u8,
    finding: []const u8 = "",
    expect: []const u8,
    file: ?[]const u8 = null,
    find: ?[]const u8 = null,
    replace: ?[]const u8 = null,
    edits: ?[]const Edit = null,
    /// Build step to run; `unit` (every test root) unless the mutation is
    /// aimed at the no-C gate, which only `test` runs.
    step: []const u8 = "unit",
};

const Outcome = enum { red, survived, wrong_failure, stale };

const Row = struct { entry: Entry, source: []const u8, outcome: Outcome };

fn edits(gpa: std.mem.Allocator, e: Entry) ![]const Edit {
    if (e.edits) |list| return list;
    const one = try gpa.alloc(Edit, 1);
    one[0] = .{ .file = e.file orelse return error.EntryWithoutFile, .find = e.find orelse return error.EntryWithoutFind, .replace = e.replace orelse return error.EntryWithoutReplace };
    return one;
}

/// Test roots that lib.zig does not reach.
const separate_roots = [_][]const u8{
    "src/engine/manifest.zig",
    "src/security_test.zig",
    "src/head_status_test.zig",
    "src/tier1_anchors.zig",
    "src/wire_test.zig",
    "src/connection_test.zig",
    "src/retry_test.zig",
    "src/engine_test.zig",
    "src/batch_test.zig",
    "src/ai_wire_test.zig",
};

/// The root whose file declares the test. A wrong answer runs no test, and the
/// mutation is then reported as survived.
fn testRoot(gpa: std.mem.Allocator, io: std.Io, name: []const u8) ![]const u8 {
    for (separate_roots) |root| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, root, gpa, .limited(16 * 1024 * 1024));
        var it = std.mem.splitSequence(u8, text, "\ntest \"");
        _ = it.next();
        while (it.next()) |rest| {
            const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
            if (std.mem.indexOf(u8, line, name) != null) return root;
        }
    }
    return "src/lib.zig";
}

fn runTests(gpa: std.mem.Allocator, io: std.Io, zig: []const u8, cache: []const u8, step: []const u8, filter: ?[]const u8) !struct { ok: bool, output: []u8 } {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(gpa, &.{ zig, "build", step, "-j1", "--test-timeout", "120s", "--cache-dir", cache });
    if (filter) |f| {
        try argv.append(gpa, try std.fmt.allocPrint(gpa, "-Dtest-filter={s}", .{f}));
        try argv.append(gpa, try std.fmt.allocPrint(gpa, "-Dtest-root={s}", .{try testRoot(gpa, io, f)}));
    }
    const result = try std.process.run(gpa, io, .{ .argv = argv.items });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    const output = try std.mem.concat(gpa, u8, &.{ result.stdout, result.stderr });
    return .{ .ok = ok, .output = output };
}

fn countOf(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, start, needle)) |at| {
        n += 1;
        start = at + 1;
    }
    return n;
}

pub fn main(init: std.process.Init) !void {
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    var args: std.ArrayList([]const u8) = .empty;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    while (it.next()) |a| try args.append(gpa, a);
    if (args.items.len < 3) {
        std.debug.print("usage: mutate <zig> <cache-dir> [record.md] [id-prefix | file.json]\n", .{});
        return error.Usage;
    }
    const zig = args.items[1];
    const cache = args.items[2];
    const record_path = if (args.items.len > 3) args.items[3] else "MUTATIONS.md";
    const only = if (args.items.len > 4) args.items[4] else "";

    // Load every mutation file, in name order.
    var names: std.ArrayList([]const u8) = .empty;
    var dir = try cwd.openDir(io, "tests/mutations", .{ .iterate = true });
    defer dir.close(io);
    var dit = dir.iterate();
    while (try dit.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".json")) try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    var rows: std.ArrayList(Row) = .empty;
    for (names.items) |name| {
        const text = try dir.readFileAlloc(io, name, gpa, .limited(4 * 1024 * 1024));
        const parsed = try std.json.parseFromSliceLeaky([]Entry, gpa, text, .{ .ignore_unknown_fields = true });
        for (parsed) |e| {
            if (!std.mem.startsWith(u8, e.id, only) and !std.mem.eql(u8, name, only)) continue;
            try rows.append(gpa, .{ .entry = e, .source = name, .outcome = .stale });
        }
    }

    var out_buf: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &out.interface;

    for (rows.items, 1..) |*row, n| {
        const list = try edits(gpa, row.entry);
        var originals = try gpa.alloc([]u8, list.len);
        var stale = false;
        for (list, 0..) |ed, i| {
            originals[i] = try cwd.readFileAlloc(io, ed.file, gpa, .limited(16 * 1024 * 1024));
        }
        // Apply every edit to the in-memory text of its file, in order.
        var mutated = try gpa.alloc([]u8, list.len);
        for (list, 0..) |ed, i| {
            var current: []const u8 = originals[i];
            for (list[0..i], 0..) |prev, j| {
                if (std.mem.eql(u8, prev.file, ed.file)) current = mutated[j];
            }
            if (countOf(current, ed.find) != 1) {
                stale = true;
                break;
            }
            mutated[i] = try std.mem.replaceOwned(u8, gpa, current, ed.find, ed.replace);
        }
        if (stale) {
            row.outcome = .stale;
            try w.print("[{d}/{d}] {s}: STALE (find not unique)\n", .{ n, rows.items.len, row.entry.id });
            try w.flush();
            continue;
        }
        for (list, 0..) |ed, i| try cwd.writeFile(io, .{ .sub_path = ed.file, .data = mutated[i] });
        const result = runTests(gpa, io, zig, cache, row.entry.step, if (std.mem.eql(u8, row.entry.step, "unit")) row.entry.expect else null);
        // Restore in reverse so a file edited twice ends at its original.
        var i = list.len;
        while (i > 0) {
            i -= 1;
            try cwd.writeFile(io, .{ .sub_path = list[i].file, .data = originals[i] });
        }
        const r = try result;
        row.outcome = if (r.ok) .survived else if (std.mem.indexOf(u8, r.output, row.entry.expect) != null) .red else .wrong_failure;
        try w.print("[{d}/{d}] {s}: {t}\n", .{ n, rows.items.len, row.entry.id, row.outcome });
        if (row.outcome == .wrong_failure) {
            const tail = r.output[r.output.len -| 1500..];
            try w.print("    expected output to contain: {s}\n    last output:\n{s}\n", .{ row.entry.expect, tail });
        }
        try w.flush();
    }

    const clean = try runTests(gpa, io, zig, cache, "test", null);
    try w.print("clean tree: {s}\n", .{if (clean.ok) "green" else "RED"});
    try w.flush();

    var red: usize = 0;
    for (rows.items) |row| {
        if (row.outcome == .red) red += 1;
    }

    var rec: std.Io.Writer.Allocating = .init(gpa);
    const rw = &rec.writer;
    try rw.print(
        \\# http_sentinel mutation record
        \\
        \\Generated by `tools/mutate.zig` with `{s}`. Each row applied one recorded
        \\edit, ran `zig build <step>` (`unit`: every test root; `test`: plus the
        \\no-C gate), and checked that the build failed with the expected test
        \\named in its output. A compile error alone does not count. The clean
        \\tree is then checked with `zig build test`.
        \\
        \\Result: {d} of {d} mutations went red as expected; clean tree {s}.
        \\
        \\| id | finding | mutated file | step | expected failure | result |
        \\|---|---|---|---|---|---|
        \\
    , .{ zig, red, rows.items.len, if (clean.ok) "green" else "RED" });
    for (rows.items) |row| {
        const list = try edits(gpa, row.entry);
        try rw.print("| {s} | {s} | `{s}` | {s} | {s} | {t} |\n", .{ row.entry.id, row.entry.finding, list[0].file, row.entry.step, row.entry.expect, row.outcome });
    }
    try cwd.writeFile(io, .{ .sub_path = record_path, .data = rec.written() });

    try w.print("{d}/{d} red; record written to {s}\n", .{ red, rows.items.len, record_path });
    try w.flush();
    if (red != rows.items.len or !clean.ok) return error.MutationRunFailed;
}
