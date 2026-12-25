//! All of the core behind one function, to compile it where there is no operating system.

const std = @import("std");
const sat = @import("root.zig");

pub const panic = std.debug.no_panic;

/// Answers a DIMACS file in the memory given: 10 satisfiable, 20 not (and checked), 0
/// neither. The model is one byte for each variable.
export fn sat_solve(in: [*]const u8, in_len: usize, model: [*]bool, model_len: usize, memory: [*]u8, memory_len: usize, steps: u64) c_int {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..memory_len]);
    return solve(fixed.allocator(), in[0..in_len], model[0..model_len], steps) catch 0;
}

fn solve(gpa: std.mem.Allocator, in: []const u8, model: []bool, steps: u64) !c_int {
    var checker: sat.Checker = .init(gpa);
    defer checker.deinit();
    var s: sat.Solver = .init(gpa, .{ .proof = checker.sink() });
    defer s.deinit();
    var reader: std.Io.Reader = .fixed(in);
    var cnf: sat.dimacs.Cnf = .init(&reader);
    defer cnf.deinit(gpa);
    try cnf.header();
    while (try cnf.next(gpa)) |c| try s.addClause(c);
    switch (try s.solve(&.{}, .{ .steps = steps })) {
        .sat => {
            for (model, 0..) |*m, v| m.* = v < sat.max_vars and s.value(.pos(@intCast(v)));
            return 10;
        },
        .unsat => return if (checker.refuted) 20 else 0,
        .unknown => return 0,
    }
}
