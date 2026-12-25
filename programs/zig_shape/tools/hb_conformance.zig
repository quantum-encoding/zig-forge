//! Runs HarfBuzz's shaping tests (as tools/hb_vectors.py writes them) and counts passes.
//!
//!     zig build hb-conformance -- <vectors.txt> <font directory> [-v] [filter]
//!
//! One line per test file, then totals. `-v` shows each failure. `filter` keeps test files whose
//! name contains it. Exit status 1 only if a test crashes or the arguments are wrong: the
//! counts are the result, and the README quotes them.
const std = @import("std");
const conformance = @import("conformance");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var verbose = false;
    var filter: []const u8 = "";
    var paths: [2][]const u8 = undefined;
    var n: usize = 0;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "-v")) verbose = true else if (n < 2) {
            paths[n] = a;
            n += 1;
        } else filter = a;
    }
    if (n < 2) {
        std.debug.print("usage: hb-conformance <vectors.txt> <font directory> [-v] [filter]\n", .{});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    const vectors = try cwd.readFileAlloc(io, paths[0], gpa, .limited(64 << 20));
    defer gpa.free(vectors);
    var dir = try cwd.openDir(io, paths[1], .{});
    defer dir.close(io);

    var fonts: std.StringHashMapUnmanaged([]u8) = .empty;
    defer {
        var it = fonts.iterator();
        while (it.next()) |e| gpa.free(e.value_ptr.*);
        fonts.deinit(gpa);
    }
    var buffer: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writerStreaming(io, &buffer);
    const out = &out_file.interface;

    var file: []const u8 = "";
    var passed: usize = 0;
    var total: usize = 0;
    var all_passed: usize = 0;
    var all: usize = 0;
    var lines = std.mem.splitScalar(u8, vectors, '\n');
    while (true) {
        const line = lines.next() orelse "";
        const v = conformance.Vector.parse(line);
        const name = if (v) |x| x.where[0 .. std.mem.indexOfScalar(u8, x.where, ':') orelse x.where.len] else "";
        if (!std.mem.eql(u8, name, file)) {
            if (total > 0) try out.print("{s}\t{d}\t{d}\n", .{ file, passed, total });
            all_passed += passed;
            all += total;
            passed = 0;
            total = 0;
            file = name;
        }
        const x = v orelse {
            if (lines.peek() == null) break;
            continue;
        };
        if (std.mem.indexOf(u8, name, filter) == null) continue;
        const e = try fonts.getOrPut(gpa, x.font);
        if (!e.found_existing) e.value_ptr.* = try dir.readFileAlloc(io, x.font, gpa, .limited(64 << 20));
        total += 1;
        const got = try conformance.run(gpa, x, e.value_ptr.*);
        defer gpa.free(got);
        if (conformance.agrees(x, got)) {
            passed += 1;
        } else if (verbose) try out.print("FAIL {s} {s}\n  text {s}  {s} {s} {s} {s}\n  want {s}\n  got  {s}\n", .{ x.where, x.font, x.text, x.script, x.direction, x.features, x.switches, x.expected, got });
    }
    try out.print("total\t{d}\t{d}\n", .{ all_passed, all });
    try out.flush();
}
