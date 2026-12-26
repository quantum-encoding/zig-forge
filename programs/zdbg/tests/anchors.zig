//! The library against LLVM's answers, and against damaged files.

const std = @import("std");
const zdbg = @import("zdbg");
const data = @import("data");
const exercise = @import("exercise");
const guard = @import("guard");
const testing = std.testing;

/// The programs in memory whose neighbours cannot be read, so that a read outside faults.
fn guarded(comptime p: guard.Place, b: []const u8) ![]u8 {
    return p.allocator().dupe(u8, b);
}

fn sameLines(gpa: std.mem.Allocator, p: data.Program, file: []const u8, debug: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const im = try zdbg.parse(arena, file, null);
    const d = if (debug) |x| try zdbg.parse(arena, x, null) else im;
    if (debug != null) try testing.expectEqualSlices(u8, im.build_id, d.build_id);
    var s: zdbg.Symbolizer = try .init(gpa, arena, im, d, .{});
    defer s.deinit();
    var lines = std.mem.tokenizeScalar(u8, p.lines, '\n');
    var count: usize = 0;
    while (lines.next()) |l| : (count += 1) {
        const bar = std.mem.findScalar(u8, l, '|').?;
        const r = try s.lookup(try std.fmt.parseInt(u64, l[0..bar], 16), arena);
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll(l[0..bar]);
        for (r.locations) |x| {
            const f = x.function orelse zdbg.dwarf.Name{};
            // LLVM names the outermost function after the symbol table.
            const name = if (x.inlined) f.best() else if (r.symbol) |y| y.name else "";
            try w.print("|{s};{f}:{d}:{d}:{d}:{d}", .{ name, x.file orelse zdbg.line.Path{}, x.line, x.column, x.discriminator, f.decl_line });
        }
        try testing.expectEqualStrings(l, out.written());
    }
    try testing.expect(count > 60);
}

test {
    _ = @import("made.zig");
    _ = @import("calls.zig");
    _ = @import("crashes.zig");
}

test "a program starts at __TEXT and not at __PAGEZERO" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (data.programs) |p| {
        const im = try zdbg.parse(arena.allocator(), p.file, null);
        // The address that both linkers use for programs, and 0 for what can be moved.
        // Nor are there symbols that some other file defines.
        for (im.symbols) |x| try testing.expect(x.addr != 0);
        try testing.expectEqual(@as(u64, if (im.format == .macho) 0x100000000 else 0), im.base());
    }
}

test "functions, inlined calls, files, lines, columns and discriminators, as llvm-symbolizer has them" {
    for (data.programs) |p| sameLines(testing.allocator, p, p.file, p.debug) catch |e| {
        std.debug.print("in {s}\n", .{p.name});
        return e;
    };
}

test "the same with every allocation and file against an unreadable page" {
    if (!guard.supported) return error.SkipZigTest;
    inline for (.{ guard.Place.end, guard.Place.start }) |place| {
        const gpa = place.allocator();
        for (data.programs) |p| {
            const file = try guarded(place, p.file);
            defer gpa.free(file);
            const debug = if (p.debug) |d| try guarded(place, d) else null;
            defer if (debug) |d| gpa.free(d);
            try sameLines(gpa, p, file, debug);
        }
    }
}

test "unwind rows, as llvm-dwarfdump has them" {
    for (data.programs) |p| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const im = try zdbg.parse(arena, p.file, null);
        const m: zdbg.unwind.Module = try .init(arena, testing.allocator, &im, &im, 0);
        const names = zdbg.machine.registerNames(im.arch);
        var lines = std.mem.tokenizeScalar(u8, p.rows, '\n');
        while (lines.next()) |l| {
            const space = std.mem.findScalar(u8, l, ' ').?;
            const row = m.rowAt(try std.fmt.parseInt(u64, l[0..space], 16)) orelse return error.NoRow;
            var out: std.Io.Writer.Allocating = .init(arena);
            try row.describe(&out.writer, names);
            try testing.expectEqualStrings(l[space + 1 ..], out.written());
        }
    }
}

test "the linkage table of AArch64, which has no unwind rows" {
    const p = for (data.programs) |p| {
        if (std.mem.eql(u8, p.name, "arm5")) break p;
    } else unreachable;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const im = try zdbg.parse(arena, p.file, null);
    const m: zdbg.unwind.Module = try .init(arena, testing.allocator, &im, &im, 0);
    // By what llvm-objdump shows of .plt: at 0x690 stp x16, x30, [sp, #-16]!, at 0x6b0 the
    // first entry of a function.
    for ([_]struct { u64, []const u8 }{ .{ 0x690, "cfa=sp0" }, .{ 0x694, "cfa=sp16 x30=[-8]" }, .{ 0x6a0, "cfa=sp16 x30=[-8]" }, .{ 0x6b0, "cfa=sp0" }, .{ 0x6bc, "cfa=sp0" } }) |x| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try (m.rowAt(x[0]) orelse return error.NoRow).describe(&out.writer, zdbg.machine.registerNames(im.arch));
        try testing.expectEqualStrings(x[1], out.written());
    }
    try testing.expectEqual(null, m.rowAt(0x68f));
    try testing.expectEqual(null, m.rowAt(0x100000));
}

test "damaged files" {
    var prng: std.Random.DefaultPrng = .init(20261225);
    const random = prng.random();
    for (data.programs) |p| for (0..60) |_| {
        const file = try testing.allocator.dupe(u8, p.file);
        defer testing.allocator.free(file);
        const debug = if (p.debug) |d| try testing.allocator.dupe(u8, d) else null;
        defer if (debug) |d| testing.allocator.free(d);
        const hurt = exercise.damage(file, random);
        try exercise.all(testing.allocator, hurt, if (debug) |d| exercise.damage(d, random) else null, random);
    };
}

test "running out of memory" {
    // Not checkAllAllocationFailures: how often an arena asks depends on whether its last
    // block could grow in place, so the count differs from run to run.
    const file = data.programs[0].file;
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        var prng: std.Random.DefaultPrng = .init(1);
        if (exercise.all(failing.allocator(), file, null, prng.random())) {
            try testing.expect(!failing.has_induced_failure);
            break;
        } else |e| try testing.expectEqual(error.OutOfMemory, e);
    }
    try testing.expect(i > 10);
}
