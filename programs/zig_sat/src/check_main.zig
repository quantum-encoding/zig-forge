//! zsat-check: checks an LRAT proof that a DIMACS CNF file has no model. It uses nothing of
//! the solver but its literals.

const std = @import("std");
const Io = std.Io;
const sat = @import("sat");

/// A proof may define this many of its own; more would be a matter of memory.
const own_variables = 1 << 22;

fn fail(comptime fmt: []const u8, args: anytype) error{Failed} {
    std.debug.print("zsat-check: " ++ fmt ++ "\n", args);
    return error.Failed;
}

pub fn main(init: std.process.Init) u8 {
    run(init) catch |e| {
        if (e != error.Failed) std.debug.print("zsat-check: {s}\n", .{@errorName(e)});
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return fail("usage: zsat-check FILE.cnf PROOF.lrat", .{});
    var checker: sat.Checker = .init(gpa);
    defer checker.deinit();
    const buffer = try gpa.alloc(u8, 1 << 18);
    defer gpa.free(buffer);
    const vars = vars: {
        const file = Io.Dir.cwd().openFile(io, args[1], .{}) catch |e| return fail("{s}: {s}", .{ args[1], @errorName(e) });
        defer file.close(io);
        var in = file.readerStreaming(io, buffer);
        var cnf: sat.dimacs.Cnf = .init(&in.interface);
        defer cnf.deinit(gpa);
        formula(gpa, &cnf, &checker) catch |e| switch (e) {
            error.BadInput => return fail("{s}:{d}: {s}", .{ args[1], cnf.input.line, cnf.input.why }),
            error.BadProof => return fail("{s}: {s}", .{ args[1], checker.failure.?.why.text() }),
            else => return e,
        };
        break :vars cnf.vars;
    };
    const file = Io.Dir.cwd().openFile(io, args[2], .{}) catch |e| return fail("{s}: {s}", .{ args[2], @errorName(e) });
    defer file.close(io);
    var in = file.readerStreaming(io, buffer);
    var proof: sat.dimacs.Lrat = .{ .input = .{ .in = &in.interface }, .vars = @min(sat.max_vars, vars + own_variables) };
    defer proof.deinit(gpa);
    while (proof.step(gpa, &checker) catch |e| switch (e) {
        error.BadInput => return fail("{s}:{d}: {s}", .{ args[2], proof.input.line, proof.input.why }),
        error.BadProof => return fail("{s}:{d}: clause {d}: {s}", .{ args[2], proof.input.line, checker.failure.?.id, checker.failure.?.why.text() }),
        else => return e,
    }) {}
    if (!checker.refuted) return fail("{s}: every step is right, but none is the empty clause", .{args[2]});
    var small: [64]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &small);
    try out.interface.writeAll("s VERIFIED UNSAT\n");
    try out.interface.flush();
}

fn formula(gpa: std.mem.Allocator, cnf: *sat.dimacs.Cnf, checker: *sat.Checker) !void {
    try cnf.header();
    while (try cnf.next(gpa)) |c| try checker.addOriginal(cnf.read, c);
}
