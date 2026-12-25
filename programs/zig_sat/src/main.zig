//! zsat: answers DIMACS CNF files the way SAT competitions expect it.

const std = @import("std");
const Io = std.Io;
const sat = @import("sat");

const usage =
    \\usage: zsat [options] [FILE.cnf]
    \\       zsat --maxsat [options] [FILE.wcnf]
    \\
    \\Reads standard input without FILE or for "-". Prints "s SATISFIABLE" with a model,
    \\"s UNSATISFIABLE" or "s UNKNOWN", and exits with 10, 20 or 0; with 1 after an error.
    \\With --maxsat it looks for the cheapest model: "o COST" and "s OPTIMUM FOUND", exit 30.
    \\
    \\  --lrat FILE         write a proof in LRAT
    \\  --drat FILE         write a proof in DRAT text
    \\  --drat-binary FILE  write a proof in binary DRAT
    \\  --no-check          do not check refutations here
    \\  --conflicts N       give up after N conflicts
    \\  --steps N           give up after N steps (about a cache line of clauses each)
    \\  --memory MIB        give up beyond this much memory for the search (default 8192)
    \\  --no-inprocess      only search
    \\  --order NAME        vsids, vmtf or alternate (default)
    \\  --stats             print counts as comments
    \\  -q, --quiet         no model
    \\  -h, --help          this text
    \\
;

const Failed = error{Failed};

fn fail(comptime fmt: []const u8, args: anytype) Failed {
    std.debug.print("zsat: " ++ fmt ++ "\n", args);
    return error.Failed;
}

const Options = struct {
    file: ?[]const u8 = null,
    proof: ?struct { path: []const u8, format: sat.proof.Format } = null,
    check: bool = true,
    limits: sat.Solver.Limits = .{},
    memory: usize = 8192 << 20,
    inprocess: bool = true,
    order: sat.Solver.Options.Decide = .alternate,
    stats: bool = false,
    quiet: bool = false,
    help: bool = false,
    maxsat: bool = false,
};

fn parse(args: []const [:0]const u8) Failed!Options {
    var o: Options = .{};
    var i: usize = 1;
    var plain = false;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        const eql = std.mem.eql;
        if (plain or a.len < 2 or a[0] != '-') {
            if (o.file != null) return fail("more than one file", .{});
            o.file = a;
        } else if (eql(u8, a, "--")) {
            plain = true;
        } else if (eql(u8, a, "-h") or eql(u8, a, "--help")) {
            o.help = true;
        } else if (eql(u8, a, "-q") or eql(u8, a, "--quiet")) {
            o.quiet = true;
        } else if (eql(u8, a, "--no-check")) {
            o.check = false;
        } else if (eql(u8, a, "--no-inprocess")) {
            o.inprocess = false;
        } else if (eql(u8, a, "--maxsat")) {
            o.maxsat = true;
        } else if (eql(u8, a, "--stats")) {
            o.stats = true;
        } else {
            const Valued = enum { @"--lrat", @"--drat", @"--drat-binary", @"--conflicts", @"--steps", @"--memory", @"--order" };
            const which = std.meta.stringToEnum(Valued, a) orelse return fail("unknown option {s}", .{a});
            i += 1;
            if (i == args.len) return fail("{s} needs a value", .{a});
            const v: []const u8 = args[i];
            switch (which) {
                .@"--lrat", .@"--drat", .@"--drat-binary" => {
                    if (o.proof != null) return fail("more than one proof", .{});
                    o.proof = .{ .path = v, .format = switch (which) {
                        .@"--lrat" => .lrat,
                        .@"--drat" => .drat,
                        else => .drat_binary,
                    } };
                },
                .@"--conflicts" => o.limits.conflicts = try number(u64, a, v),
                .@"--steps" => o.limits.steps = try number(u64, a, v),
                .@"--memory" => o.memory = std.math.mul(usize, try number(usize, a, v), 1 << 20) catch return fail("{s}: too large", .{a}),
                .@"--order" => o.order = std.meta.stringToEnum(sat.Solver.Options.Decide, v) orelse return fail("unknown order {s}", .{v}),
            }
        }
    }
    if (o.maxsat and o.proof != null) return fail("--maxsat writes no proof", .{});
    return o;
}

fn number(comptime T: type, name: []const u8, v: []const u8) Failed!T {
    return std.fmt.parseInt(T, v, 10) catch fail("{s}: not a number: {s}", .{ name, v });
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |e| {
        switch (e) {
            error.Failed => {},
            error.OutOfMemory => std.debug.print("zsat: out of memory\n", .{}),
            else => std.debug.print("zsat: {s}\n", .{@errorName(e)}),
        }
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    const o = try parse(try init.minimal.args.toSlice(init.arena.allocator()));
    var out_buffer: [1 << 16]u8 = undefined;
    var out_writer = Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &out_writer.interface;
    if (o.help) {
        try out.writeAll(usage);
        try out.flush();
        return 0;
    }

    const name = o.file orelse "-";
    const from_stdin = std.mem.eql(u8, name, "-");
    const in_file = if (from_stdin) Io.File.stdin() else Io.Dir.cwd().openFile(io, name, .{}) catch |e| return fail("{s}: {s}", .{ name, @errorName(e) });
    defer if (!from_stdin) in_file.close(io);
    const in_buffer = try gpa.alloc(u8, 1 << 18);
    defer gpa.free(in_buffer);
    var in = in_file.readerStreaming(io, in_buffer);

    if (o.maxsat) return maxsat(gpa, o, name, &in, out);

    var proof_buffer: [1 << 16]u8 = undefined;
    var proof_writer: Io.File.Writer = undefined;
    const proof_file: ?Io.File = if (o.proof) |p| Io.Dir.cwd().createFile(io, p.path, .{}) catch |e| return fail("{s}: {s}", .{ p.path, @errorName(e) }) else null;
    defer if (proof_file) |f| f.close(io);
    var written: sat.proof.File = undefined;
    if (proof_file) |f| {
        proof_writer = f.writerStreaming(io, &proof_buffer);
        written = .{ .w = &proof_writer.interface, .format = o.proof.?.format };
    }

    var checker: sat.Checker = .init(gpa);
    defer checker.deinit();
    var both: sat.proof.Tee = undefined;
    const sink: ?sat.proof.Sink = if (proof_file != null and o.check) both: {
        both = .{ .a = written.sink(), .b = checker.sink() };
        break :both both.sink();
    } else if (proof_file != null) written.sink() else if (o.check) checker.sink() else null;

    var s: sat.Solver = .init(gpa, .{
        .proof = sink,
        .memory_max = o.memory,
        .single_shot = true,
        .inprocess = o.inprocess,
        .decide = o.order,
    });
    defer s.deinit();
    var cnf: sat.dimacs.Cnf = .init(&in.interface);
    defer cnf.deinit(gpa);
    const read: ?sat.Solver.Result = load(gpa, &s, &cnf) catch |e| switch (e) {
        error.BadInput => return fail("{s}:{d}: {s}", .{ name, cnf.input.line, cnf.input.why }),
        error.ReadFailed => return fail("{s}: {s}", .{ name, @errorName(in.err orelse error.Unexpected) }),
        else => |x| return x,
    };
    const answer = read orelse s.solve(&.{}, o.limits) catch |e| switch (e) {
        error.ProofFailed => {
            if (checker.failure) |f| return fail("the refutation is wrong at step {d}: {s}. This is a bug.", .{ f.id, f.why.text() });
            return fail("{s}: {s}", .{ o.proof.?.path, @errorName(proof_writer.err orelse error.Unexpected) });
        },
        error.WrongModel => return fail("the model is wrong. This is a bug.", .{}),
        else => |x| return x,
    };
    if (proof_file != null) proof_writer.interface.flush() catch
        return fail("{s}: {s}", .{ o.proof.?.path, @errorName(proof_writer.err orelse error.Unexpected) });

    if (o.stats) try stats(out, &s);
    const status: u8 = switch (answer) {
        .sat => sat: {
            try out.writeAll("s SATISFIABLE\n");
            if (!o.quiet) try model(out, s.model.items);
            break :sat 10;
        },
        .unsat => unsat: {
            if (o.check and !checker.refuted) return fail("the refutation is incomplete. This is a bug.", .{});
            try out.writeAll("s UNSATISFIABLE\n");
            break :unsat 20;
        },
        .unknown => |why| unknown: {
            try out.print("c gave up at the limit on {s}\ns UNKNOWN\n", .{@tagName(why)});
            break :unknown 0;
        },
    };
    try out.flush();
    return status;
}

/// Null when all went in.
fn load(gpa: std.mem.Allocator, s: *sat.Solver, cnf: *sat.dimacs.Cnf) !?sat.Solver.Result {
    try cnf.header();
    while (try cnf.next(gpa)) |c| s.addClause(c) catch |e| switch (e) {
        error.OutOfMemory => return .{ .unknown = .memory },
        else => return e,
    };
    return null;
}

fn stats(out: *Io.Writer, s: *const sat.Solver) !void {
    // 0.16 has `fields` where 0.17 has `field_names`.
    const info = @typeInfo(sat.Solver.Stats).@"struct";
    if (@hasField(@TypeOf(info), "field_names")) {
        inline for (info.field_names) |f| try out.print("c {s} {d}\n", .{ f, @field(s.stats, f) });
    } else inline for (info.fields) |f| try out.print("c {s} {d}\n", .{ f.name, @field(s.stats, f.name) });
    try out.print("c memory_peak {d}\n", .{s.memory.peak});
}

/// Variables that occur in no clause and have a higher number than all that do are left out.
fn model(out: *Io.Writer, values: []const bool) !void {
    var column: usize = 0;
    for (0..values.len + 1) |i| {
        var text: [16]u8 = undefined;
        const n: i32 = if (i == values.len) 0 else (sat.Lit{ .v = @intCast(i), .negative = !values[i] }).toDimacs();
        const t = try std.fmt.bufPrint(&text, " {d}", .{n});
        if (column == 0 or column + t.len > 78) {
            try out.writeAll(if (column == 0) "v" else "\nv");
            column = 1;
        }
        try out.writeAll(t);
        column += t.len;
    }
    try out.writeByte('\n');
}

fn maxsat(gpa: std.mem.Allocator, o: Options, name: []const u8, in: *Io.File.Reader, out: *Io.Writer) !u8 {
    var checker: sat.Checker = .init(gpa);
    defer checker.deinit();
    var m: sat.MaxSat = .init(gpa, .{
        .proof = if (o.check) checker.sink() else null,
        .memory_max = o.memory,
        .inprocess = o.inprocess,
        .decide = o.order,
    });
    defer m.deinit();
    var vars: usize = 0;
    var file: sat.dimacs.Wcnf = .init(&in.interface);
    defer file.deinit(gpa);
    const answer = weigh(gpa, &m, &file, &vars, o.limits) catch |e| switch (e) {
        error.BadInput => return fail("{s}:{d}: {s}", .{ name, file.input.line, file.input.why }),
        error.ReadFailed => return fail("{s}: {s}", .{ name, @errorName(in.err orelse error.Unexpected) }),
        error.WeightTooLarge => return fail("{s}: the weights add up to more than 64 bits", .{name}),
        error.ProofFailed => return fail("a refutation is wrong at step {d}: {s}. This is a bug.", .{ checker.failure.?.id, checker.failure.?.why.text() }),
        else => |x| return x,
    };
    if (o.stats) {
        try stats(out, &m.solver);
        try out.print("c cores {d}\nc lower_bound {d}\n", .{ m.core_count, m.lower });
    }
    if (answer != .unsat) if (m.upper) |cost| try out.print("o {d}\n", .{cost});
    const status: u8 = switch (answer) {
        .optimum => optimum: {
            try out.writeAll("s OPTIMUM FOUND\n");
            break :optimum 30;
        },
        .unsat => unsat: {
            if (o.check and !checker.refuted) return fail("the refutation is incomplete. This is a bug.", .{});
            try out.writeAll("s UNSATISFIABLE\n");
            break :unsat 20;
        },
        .unknown => |why| unknown: {
            try out.print("c gave up at the limit on {s}, the cost is at least {d}\ns {s}\n", .{ @tagName(why), m.lower, if (m.upper == null) "UNKNOWN" else "SATISFIABLE" });
            break :unknown if (m.upper == null) 0 else 10;
        },
    };
    // The solver's own variables come after those of the file.
    if (answer != .unsat and m.upper != null and !o.quiet) try model(out, m.model.items[0..vars]);
    try out.flush();
    return status;
}

fn weigh(gpa: std.mem.Allocator, m: *sat.MaxSat, file: *sat.dimacs.Wcnf, vars: *usize, limits: sat.Solver.Limits) !sat.MaxSat.Result {
    // All of the file first: soft clauses take variables beyond its last one.
    var weights: std.ArrayList(struct { ?u64, usize }) = .empty;
    defer weights.deinit(gpa);
    var lits: std.ArrayList(sat.Lit) = .empty;
    defer lits.deinit(gpa);
    while (try file.next(gpa)) |c| {
        for (c.lits) |l| vars.* = @max(vars.*, @as(usize, l.v) + 1);
        try lits.appendSlice(gpa, c.lits);
        try weights.append(gpa, .{ c.weight, c.lits.len });
    }
    fill(m, weights.items, lits.items, vars.*) catch |e| switch (e) {
        error.OutOfMemory => return .{ .unknown = .memory },
        else => return e,
    };
    return m.solve(limits);
}

fn fill(m: *sat.MaxSat, weights: anytype, lits: []const sat.Lit, vars: usize) !void {
    try m.solver.reserveVars(vars);
    var at: usize = 0;
    for (weights) |w| {
        const c = lits[at..][0..w[1]];
        at += w[1];
        if (w[0]) |x| try m.addSoft(c, x) else try m.addHard(c);
    }
}
