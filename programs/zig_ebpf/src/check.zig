//! Looks for what the kernel's verifier would refuse, and says it in a sentence. It knows
//! much less than the verifier: silence here means nothing, and only the kernel decides.
//!
//! A finding is `certain` when it holds on every path to the instruction, or needs no path at
//! all. The others hold on some path through the branches; the kernel follows the same paths,
//! but it can know from the values that one of them is never taken. A certain finding can be
//! wrong in the same way only when no path to the instruction can be taken at all.
//!
//! `reserved_field` is not certain either. RFC 9669 forbids it, but Linux overlooks some.

const std = @import("std");
const insn = @import("insn.zig");
const helpers = @import("helpers.zig");
const max_insns = @import("asm.zig").max_insns;
const Insn = insn.Insn;
const Op = insn.Op;
const Reg = insn.Reg;
const Allocator = std.mem.Allocator;

/// What is in r1 when the program starts.
pub const Context = enum {
    /// Unknown: loads through it are not judged.
    other,
    /// `struct xdp_md`
    xdp,
    /// `struct __sk_buff` of a tc classifier or action.
    skb,
};

pub const Problem = enum {
    empty,
    too_long,
    unknown_opcode,
    bad_register,
    reserved_field,
    bad_ld64,
    jump_outside,
    jump_into_ld64,
    jump_to_other_function,
    falls_off_end,
    unreachable_code,
    never_ends,
    too_many_frames,
    stack_too_large,
    frame_pointer_written,
    uninitialised,
    clobbered_by_call,
    no_return_value,
    shift_too_large,
    division_by_zero,
    pointer_arithmetic,
    not_a_pointer,
    maybe_null,
    stack_bounds,
    stack_alignment,
    packet_bounds,
    packet_moved,
    context_bounds,
    context_write,
    atomic_place,
    unknown_helper,

    pub fn text(p: Problem) []const u8 {
        return switch (p) {
            .empty => "the program has no instructions",
            .too_long => "a program can have 1,000,000 instructions at most",
            .unknown_opcode => insn.errorText(error.UnknownOpcode),
            .bad_register => insn.errorText(error.BadRegister),
            .reserved_field => insn.errorText(error.ReservedField),
            .bad_ld64 => insn.errorText(error.BadLd64),
            .jump_outside => "the target is outside the program",
            .jump_into_ld64 => "the target is the second half of a 64-bit immediate",
            .jump_to_other_function => "the jump leaves its function; only a call may do that",
            .falls_off_end => "the function has to end with exit or goto",
            .unreachable_code => "no path leads here, and the kernel refuses dead code",
            .never_ends => "from here no path leads to an exit",
            .too_many_frames => "calls are nested more than 8 deep, or a function calls itself",
            .stack_too_large => "the functions of one call chain use more than 512 bytes of stack together",
            .frame_pointer_written => "r10 is the frame pointer and read only",
            .uninitialised => "the register is read before anything was written to it",
            .clobbered_by_call => "the register was lost in a call: r1 to r5 do not survive one",
            .no_return_value => "r0 has to be set before the program exits",
            .shift_too_large => "the shift is as wide as the register or wider",
            .division_by_zero => "division by the constant 0",
            .pointer_arithmetic => "the only arithmetic allowed on a pointer is 64-bit addition and subtraction of numbers",
            .not_a_pointer => "the address is a number, not a pointer",
            .maybe_null => "the map lookup can have returned null; compare with 0 first",
            .stack_bounds => "the access is outside the 512 bytes of the stack, r10 - 512 to r10 - 1",
            .stack_alignment => "accesses to the stack have to be aligned to their size",
            .packet_bounds => "the access is beyond what was compared with data_end",
            .packet_moved => "a call may have moved the packet since the pointer was loaded; load and compare it again",
            .context_bounds => "the context has no field there",
            .context_write => "this context is read only",
            .atomic_place => "atomic operations work on the stack and on map values, not on the packet or the context",
            .unknown_helper => "there is no helper with this number",
        };
    }
};

pub const Finding = struct {
    at: u32,
    problem: Problem,
    certain: bool = true,
    reg: ?Reg = null,

    pub fn format(f: Finding, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}: ", .{f.at});
        if (f.reg) |r| try w.print("r{d}: ", .{@intFromEnum(r)});
        try w.writeAll(f.problem.text());
        if (!f.certain and f.problem != .reserved_field) try w.writeAll(" (on some path)");
    }
};

/// Fills `out` as far as there is room, in the order of the program, and returns that part.
/// Problems of structure hide the others.
/// An `out` without room gets nothing, whatever is wrong.
pub fn check(gpa: Allocator, code: []const Insn, context: Context, out: []Finding) Allocator.Error![]Finding {
    var found: std.ArrayList(Finding) = .initBuffer(out);
    if (code.len == 0 or code.len > max_insns) {
        found.appendBounded(.{ .at = 0, .problem = if (code.len == 0) .empty else .too_long }) catch {};
        return found.items;
    }
    var c: Checker = .{ .gpa = gpa, .code = code, .context = context, .found = &found, .marks = try gpa.alloc(Mark, code.len), .func = &.{} };
    defer c.deinit();
    @memset(c.marks, .{});
    if (try c.structure()) try c.flow();
    std.mem.sort(Finding, found.items, {}, struct {
        fn less(_: void, a: Finding, b: Finding) bool {
            return a.at < b.at;
        }
    }.less);
    return found.items;
}

const Mark = packed struct(u8) {
    /// An instruction starts here.
    start: bool = false,
    /// A function starts here.
    entry: bool = false,
    /// Two paths can meet here, or one can begin.
    leader: bool = false,
    reached: bool = false,
    ends: bool = false,
    _: u3 = 0,
};

const Value = union(enum) {
    uninit,
    /// Lost in a call.
    lost,
    /// Set on some paths only.
    maybe,
    /// Set, and nothing else is known.
    other,
    number: ?u64,
    context,
    /// Distance from the frame pointer of the function that owns it.
    stack: i32,
    /// Distance from the start of the packet.
    packet: i32,
    packet_end,
    packet_stale,
    /// From the lookup at this instruction.
    value_or_null: u32,
    value,

    fn isPointer(v: Value) bool {
        return switch (v) {
            .context, .stack, .packet, .packet_end, .value => true,
            else => false,
        };
    }

    fn join(a: Value, b: Value) Value {
        if (std.meta.eql(a, b)) return a;
        const unset_a = a == .uninit or a == .lost or a == .maybe;
        const unset_b = b == .uninit or b == .lost or b == .maybe;
        if (unset_a and unset_b and a != .maybe and b != .maybe) return .uninit;
        if (unset_a or unset_b) return .maybe;
        if (a == .number and b == .number) return .{ .number = null };
        return .other;
    }
};

const State = struct {
    regs: [11]Value = @splat(.uninit),
    /// Bytes of the packet proven to be there: on every path, and on the best one.
    proven: u16 = 0,
    proven_best: u16 = 0,

    fn get(s: *const State, r: Reg) Value {
        return s.regs[@intFromEnum(r)];
    }

    /// Whether `s` changed.
    fn join(s: *State, t: *const State) bool {
        const old = s.*;
        for (&s.regs, t.regs) |*a, b| a.* = a.join(b);
        s.proven = @min(s.proven, t.proven);
        s.proven_best = @max(s.proven_best, t.proven_best);
        return !std.meta.eql(old, s.*);
    }
};

const none = std.math.maxInt(u32);

const Checker = struct {
    gpa: Allocator,
    code: []const Insn,
    context: Context,
    found: *std.ArrayList(Finding),
    /// How many there were, whether `found` had room for them or not.
    reported: usize = 0,
    marks: []Mark,
    /// Entry points in order.
    func: []u32,
    /// Of each function, whether it or one that it calls can move the packet.
    moves: []bool = &.{},
    /// For each leader that a path reached, what is known there.
    states: std.AutoHashMapUnmanaged(u32, State) = .empty,
    work: std.ArrayList(u32) = .empty,
    /// Set in the pass that reports.
    reporting: bool = true,

    fn deinit(c: *Checker) void {
        c.gpa.free(c.marks);
        c.gpa.free(c.func);
        c.gpa.free(c.moves);
        c.states.deinit(c.gpa);
        c.work.deinit(c.gpa);
    }

    fn report(c: *Checker, f: Finding) void {
        if (!c.reporting) return;
        c.reported += 1;
        c.found.appendBounded(f) catch {};
    }

    /// Only for code that `structure` has been through.
    fn op(c: *const Checker, at: usize) insn.Decoded {
        // zig-lens-ignore: CATCH-UNREACHABLE structure() ends the check if one does not decode
        return insn.decode(c.code, at) catch unreachable;
    }

    const Edges = struct {
        /// Where a jump or call goes.
        to: ?i64 = null,
        /// The next instruction runs after this one.
        falls: bool = true,
        kind: enum { jump, call, address } = .jump,
    };

    fn edges(at: usize, d: insn.Decoded) Edges {
        const next: i64 = @intCast(at + 1);
        return switch (d.op) {
            .exit => .{ .falls = false },
            .goto => |g| .{ .to = next + g.off, .falls = false },
            .jump => |j| .{ .to = next + j.off },
            .call => |k| if (k.kind == .local) .{ .to = next + k.imm, .kind = .call } else .{},
            .ld64 => |l| if (l.kind == .code_addr) .{ .to = next + @as(i32, @bitCast(@as(u32, @truncate(l.value)))), .kind = .address } else .{},
            else => .{},
        };
    }

    fn functionOf(c: *const Checker, at: usize) usize {
        return std.sort.upperBound(u32, c.func, @as(u32, @intCast(at)), struct {
            fn order(x: u32, y: u32) std.math.Order {
                return std.math.order(x, y);
            }
        }.order) - 1;
    }

    fn functionEnd(c: *const Checker, f: usize) usize {
        return if (f + 1 < c.func.len) c.func[f + 1] else c.code.len;
    }

    /// Instructions, jumps, functions, reachability. False when something is wrong.
    fn structure(c: *Checker) Allocator.Error!bool {
        const before = c.reported;
        var at: usize = 0;
        while (at < c.code.len) {
            const d = insn.decode(c.code, at) catch |e| {
                c.report(.{ .at = @intCast(at), .certain = e != error.ReservedField, .problem = switch (e) {
                    error.UnknownOpcode => .unknown_opcode,
                    error.BadRegister => .bad_register,
                    error.ReservedField => .reserved_field,
                    error.BadLd64 => .bad_ld64,
                } });
                return false;
            };
            c.marks[at].start = true;
            at += d.len;
        }
        c.marks[0].entry = true;
        c.marks[0].leader = true;
        var it = c.each();
        while (it.next()) |i| {
            const e = edges(i.at, i.d);
            const to = e.to orelse continue;
            if (to < 0 or to >= c.code.len) {
                c.report(.{ .at = i.at, .problem = .jump_outside });
                continue;
            }
            const m = &c.marks[@intCast(to)];
            if (!m.start) {
                c.report(.{ .at = i.at, .problem = .jump_into_ld64 });
                continue;
            }
            m.leader = true;
            if (e.kind != .jump) m.entry = true;
            if (i.at + i.d.len < c.code.len and i.d.op == .jump) c.marks[i.at + i.d.len].leader = true;
        }
        if (c.reported != before) return false;

        var functions: std.ArrayList(u32) = .empty;
        defer functions.deinit(c.gpa);
        for (c.marks, 0..) |m, i| if (m.entry) try functions.append(c.gpa, @intCast(i));
        c.func = try functions.toOwnedSlice(c.gpa);

        it = c.each();
        while (it.next()) |i| {
            const e = edges(i.at, i.d);
            const f = c.functionOf(i.at);
            if (e.kind == .jump and e.to != null and c.functionOf(@intCast(e.to.?)) != f)
                c.report(.{ .at = i.at, .problem = .jump_to_other_function });
            if (e.falls and i.at + i.d.len == c.functionEnd(f)) c.report(.{ .at = i.at, .problem = .falls_off_end });
        }
        if (c.reported != before) return false;
        try c.reach();
        if (c.reported == before) try c.calls();
        return c.reported == before;
    }

    const Each = struct {
        c: *const Checker,
        at: usize = 0,

        fn next(e: *Each) ?struct { at: u32, d: insn.Decoded } {
            if (e.at >= e.c.code.len) return null;
            const at = e.at;
            const d = e.c.op(at);
            e.at += d.len;
            return .{ .at = @intCast(at), .d = d };
        }
    };

    fn each(c: *const Checker) Each {
        return .{ .c = c };
    }

    /// Dead code, and code that no exit can be reached from.
    fn reach(c: *Checker) Allocator.Error!void {
        c.marks[0].reached = true;
        try c.work.append(c.gpa, 0);
        while (c.work.pop()) |at| {
            const d = c.op(at);
            const e = edges(at, d);
            const next: [2]?i64 = .{ e.to, if (e.falls) at + d.len else null };
            for (next) |n| if (n) |to| {
                const m = &c.marks[@intCast(to)];
                if (m.reached) continue;
                m.reached = true;
                try c.work.append(c.gpa, @intCast(to));
            };
        }
        var it = c.each();
        var dead = false;
        while (it.next()) |i| {
            const is_dead = !c.marks[i.at].reached;
            if (is_dead and !dead) c.report(.{ .at = i.at, .problem = .unreachable_code });
            dead = is_dead;
        }
        if (dead) return;

        // Backwards from the exits. `first[t]` starts the list of jumps to t.
        const lists = try c.gpa.alloc(u32, c.code.len * 2);
        defer c.gpa.free(lists);
        @memset(lists, none);
        const first = lists[0..c.code.len];
        const same = lists[c.code.len..];
        it = c.each();
        while (it.next()) |i| {
            const e = edges(i.at, i.d);
            if (e.kind == .jump) if (e.to) |to| {
                same[i.at] = first[@intCast(to)];
                first[@intCast(to)] = i.at;
            };
            if (i.d.op == .exit) {
                c.marks[i.at].ends = true;
                try c.work.append(c.gpa, i.at);
            }
        }
        while (c.work.pop()) |at| {
            var from = first[at];
            while (from != none) : (from = same[from]) try c.markEnds(from);
            if (at == 0) continue;
            var before = at - 1;
            if (!c.marks[before].start) before -= 1;
            if (edges(before, c.op(before)).falls) try c.markEnds(before);
        }
        it = c.each();
        while (it.next()) |i| if (!c.marks[i.at].ends) {
            return c.report(.{ .at = i.at, .problem = .never_ends });
        };
    }

    fn markEnds(c: *Checker, at: u32) Allocator.Error!void {
        if (c.marks[at].ends) return;
        c.marks[at].ends = true;
        try c.work.append(c.gpa, at);
    }

    /// Depth and stack of the chains of calls. The stack of a function is as deep as its
    /// deepest access through r10 itself.
    fn calls(c: *Checker) Allocator.Error!void {
        const n = c.func.len;
        const Call = struct { from: u32, to: u32, at: u32 };
        var list: std.ArrayList(Call) = .empty;
        defer list.deinit(c.gpa);
        const depth = try c.gpa.alloc(u32, n * 3);
        defer c.gpa.free(depth);
        @memset(depth, 0);
        c.moves = try c.gpa.alloc(bool, n);
        @memset(c.moves, false);
        const own = depth[0..n];
        const frames = depth[n..][0..n];
        const total = depth[2 * n ..];
        var it = c.each();
        var f: usize = 0;
        while (it.next()) |i| {
            if (i.at >= c.functionEnd(f)) f += 1;
            const e = edges(i.at, i.d);
            if (e.kind == .call) try list.append(c.gpa, .{ .from = @intCast(f), .to = @intCast(c.functionOf(@intCast(e.to.?))), .at = i.at });
            if (i.d.op == .call) switch (i.d.op.call.kind) {
                .local => {},
                .kfunc => c.moves[f] = true,
                .helper => c.moves[f] = c.moves[f] or if (helpers.get(i.d.op.call.imm)) |h| h.moves_packet else true,
            };
            const off: i16 = switch (i.d.op) {
                .load => |l| if (l.src == insn.fp) l.off else 0,
                .store => |s| if (s.dst == insn.fp) s.off else 0,
                .atomic => |a| if (a.dst == insn.fp) a.off else 0,
                else => 0,
            };
            // Beyond 512 it is reported at the access.
            if (off < 0 and off >= -512) own[f] = @max(own[f], @as(u32, @intCast(-@as(i32, off))));
        }
        // Longest paths, a call at a time. The ninth round only changes something if there are
        // nine frames, and then the chain is too deep whether it is a cycle or not.
        @memcpy(total, own);
        @memset(frames, 1);
        for (0..9) |_| {
            var changed = false;
            for (list.items) |k| {
                const deep = frames[k.to] + 1;
                const bytes = @min(own[k.from] + total[k.to], 1 << 20);
                if (deep > 8) return c.report(.{ .at = k.at, .problem = .too_many_frames });
                if (deep > frames[k.from] or bytes > total[k.from] or (c.moves[k.to] and !c.moves[k.from])) {
                    c.moves[k.from] = c.moves[k.from] or c.moves[k.to];
                    frames[k.from] = @max(deep, frames[k.from]);
                    total[k.from] = @max(bytes, total[k.from]);
                    changed = true;
                }
            }
            if (!changed) break;
        }
        for (list.items) |k| if (own[k.from] + total[k.to] > 512) return c.report(.{ .at = k.at, .problem = .stack_too_large });
    }

    /// What is in the registers, joined over all paths until nothing changes; then once more
    /// over the result to report.
    fn flow(c: *Checker) Allocator.Error!void {
        c.reporting = false;
        var start: State = .{};
        start.regs[1] = .context;
        start.regs[10] = .{ .stack = 0 };
        try c.states.put(c.gpa, 0, start);
        try c.work.append(c.gpa, 0);
        // It ends by itself, but a hostile program can make that take long.
        var budget: usize = c.code.len * 32 + 4096;
        while (c.work.pop()) |leader| {
            const used = try c.block(leader);
            if (used >= budget) return;
            budget -= used;
        }
        c.reporting = true;
        for (c.marks, 0..) |m, at| {
            if (m.leader and c.states.contains(@intCast(at))) _ = try c.block(@intCast(at));
        }
    }

    fn arrive(c: *Checker, at: usize, s: *const State) Allocator.Error!void {
        if (c.reporting) return;
        const g = try c.states.getOrPut(c.gpa, @intCast(at));
        if (g.found_existing) {
            if (!g.value_ptr.join(s)) return;
        } else g.value_ptr.* = s.*;
        try c.work.append(c.gpa, @intCast(at));
    }

    /// Runs from a leader to the next one, a jump or an exit. Returns how many instructions.
    fn block(c: *Checker, leader: u32) Allocator.Error!usize {
        var s = c.states.get(leader).?;
        var at: u32 = leader;
        var n: usize = 0;
        while (true) {
            n += 1;
            const d = c.op(at);
            c.step(&s, at, d.op);
            const e = edges(at, d);
            const next = at + d.len;
            switch (e.kind) {
                .jump => switch (d.op) {
                    .exit => return n,
                    .goto => {
                        try c.arrive(@intCast(e.to.?), &s);
                        return n;
                    },
                    .jump => |j| {
                        const known = decided(&s, j);
                        if (known != false) {
                            var t = s;
                            refine(&t, j, true);
                            try c.arrive(@intCast(e.to.?), &t);
                        }
                        if (known != true) {
                            refine(&s, j, false);
                            try c.arrive(next, &s);
                        }
                        return n;
                    },
                    else => {},
                },
                .call => {
                    var t: State = .{};
                    for (1..6) |r| t.regs[r] = s.regs[r];
                    t.regs[10] = .{ .stack = 0 };
                    t.proven = s.proven;
                    t.proven_best = s.proven_best;
                    // What was never set is only wrong if the function reads it.
                    try c.arrive(@intCast(e.to.?), &t);
                    lose(&s);
                    s.regs[0] = .other;
                    if (c.moves[c.functionOf(@intCast(e.to.?))]) forgetPacket(&s, .other);
                },
                .address => {
                    var t: State = .{};
                    for (1..6) |r| t.regs[r] = .other;
                    t.regs[10] = .{ .stack = 0 };
                    try c.arrive(@intCast(e.to.?), &t);
                },
            }
            at = next;
            if (c.marks[at].leader) {
                try c.arrive(at, &s);
                return n;
            }
        }
    }

    fn lose(s: *State) void {
        for (s.regs[1..6]) |*r| r.* = .lost;
    }

    fn forgetPacket(s: *State, v: Value) void {
        for (&s.regs) |*r| if (r.* == .packet or r.* == .packet_end) {
            r.* = v;
        };
        s.proven = 0;
        s.proven_best = 0;
    }

    /// Reports a read of what is not there.
    fn read(c: *Checker, s: *const State, at: u32, r: Reg) Value {
        const v = s.get(r);
        switch (v) {
            .uninit => c.report(.{ .at = at, .problem = .uninitialised, .reg = r }),
            .lost => c.report(.{ .at = at, .problem = .clobbered_by_call, .reg = r }),
            .maybe => c.report(.{ .at = at, .problem = .uninitialised, .reg = r, .certain = false }),
            else => return v,
        }
        return .other;
    }

    fn readOperand(c: *Checker, s: *const State, at: u32, o: insn.Operand) Value {
        return switch (o) {
            .reg => |r| c.read(s, at, r),
            .imm => |v| .{ .number = @bitCast(@as(i64, v)) },
        };
    }

    fn write(c: *Checker, s: *State, at: u32, r: Reg, v: Value) void {
        if (r == insn.fp) return c.report(.{ .at = at, .problem = .frame_pointer_written, .reg = r });
        s.regs[@intFromEnum(r)] = v;
    }

    fn step(c: *Checker, s: *State, at: u32, o: Op) void {
        const unknown: Value = .{ .number = null };
        switch (o) {
            .alu => |a| {
                const y = c.readOperand(s, at, a.src);
                const x: Value = if (a.op == .mov) .other else c.read(s, at, a.dst);
                c.write(s, at, a.dst, c.alu(at, a, x, y));
            },
            .neg => |n| {
                _ = c.read(s, at, n.dst);
                c.write(s, at, n.dst, unknown);
            },
            .movsx => |m| {
                _ = c.read(s, at, m.src);
                c.write(s, at, m.dst, unknown);
            },
            .swap => |w| {
                _ = c.read(s, at, w.dst);
                c.write(s, at, w.dst, unknown);
            },
            .load => |l| {
                const base = c.read(s, at, l.src);
                c.access(s, at, l.src, base, l.off, l.size, false);
                c.write(s, at, l.dst, switch (base) {
                    .context => c.contextField(l.off, l.size),
                    .packet => unknown,
                    // Only a whole pointer is one.
                    else => if (l.size == .dw) .other else unknown,
                });
            },
            .load_acquire => |l| {
                c.access(s, at, l.src, c.read(s, at, l.src), l.off, l.size, false);
                c.write(s, at, l.dst, .other);
            },
            .store => |w| {
                _ = c.readOperand(s, at, w.src);
                c.access(s, at, w.dst, c.read(s, at, w.dst), w.off, w.size, true);
            },
            .store_release => |w| {
                _ = c.read(s, at, w.src);
                c.access(s, at, w.dst, c.read(s, at, w.dst), w.off, w.size, true);
            },
            .atomic => |a| {
                _ = c.read(s, at, a.src);
                if (a.op == .cmpxchg) _ = c.read(s, at, .r0);
                const base = c.read(s, at, a.dst);
                if (base == .packet or base == .context)
                    c.report(.{ .at = at, .problem = .atomic_place, .reg = a.dst })
                else
                    c.access(s, at, a.dst, base, a.off, a.size, true);
                switch (a.op) {
                    .add, .@"or", .@"and", .xor => {},
                    .cmpxchg => c.write(s, at, .r0, .other),
                    else => c.write(s, at, a.src, .other),
                }
            },
            .jump => |j| {
                _ = c.read(s, at, j.dst);
                _ = c.readOperand(s, at, j.src);
            },
            .goto => {},
            .call => |k| switch (k.kind) {
                .local => {},
                .kfunc => {
                    lose(s);
                    s.regs[0] = .other;
                    forgetPacket(s, .other);
                },
                .helper => {
                    const h = helpers.get(k.imm);
                    if (h) |known| {
                        for (1..@as(usize, known.args) + 1) |r| _ = c.read(s, at, @enumFromInt(r));
                    } else c.report(.{ .at = at, .problem = .unknown_helper });
                    lose(s);
                    s.regs[0] = if (k.imm == 1) .{ .value_or_null = at } else .other;
                    if (h == null or h.?.moves_packet) forgetPacket(s, .packet_stale);
                },
            },
            .exit => {
                // What a function returns is its caller's business.
                if (c.functionOf(at) != 0) return;
                switch (s.regs[0]) {
                    .uninit, .lost => c.report(.{ .at = at, .problem = .no_return_value }),
                    .maybe => c.report(.{ .at = at, .problem = .no_return_value, .certain = false }),
                    else => {},
                }
            },
            .ld64 => |l| c.write(s, at, l.dst, if (l.kind == .value) .{ .number = l.value } else .other),
            .packet => |p| {
                // The context has to be in r6.
                _ = c.read(s, at, .r6);
                if (p.index) |r| _ = c.read(s, at, r);
                lose(s);
                s.regs[0] = unknown;
            },
        }
    }

    fn alu(c: *Checker, at: u32, a: @FieldType(Op, "alu"), x: Value, y: Value) Value {
        if (a.src == .imm) {
            const v = a.src.imm;
            switch (a.op) {
                .lsh, .rsh, .arsh => if (v < 0 or v >= @as(i32, if (a.wide) 64 else 32)) c.report(.{ .at = at, .problem = .shift_too_large }),
                .div, .sdiv, .mod, .smod => if (v == 0) c.report(.{ .at = at, .problem = .division_by_zero }),
                else => {},
            }
        }
        const unknown: Value = .{ .number = null };
        if (a.op == .mov) {
            if (a.wide) return y;
            if (y == .number) return .{ .number = if (y.number) |v| @as(u32, @truncate(v)) else null };
            return unknown;
        }
        if (x.isPointer() or y.isPointer()) {
            const moves = a.wide and (a.op == .add or a.op == .sub);
            if (!moves) {
                // 32-bit subtraction gives a number to who may see addresses.
                if (a.wide or a.op != .sub) c.report(.{ .at = at, .problem = .pointer_arithmetic, .reg = if (x.isPointer()) a.dst else a.src.reg });
                return unknown;
            }
            if (x.isPointer() and y.isPointer()) {
                if (a.op == .add) c.report(.{ .at = at, .problem = .pointer_arithmetic, .reg = a.dst });
                return .{ .number = null };
            }
            const p = if (x.isPointer()) x else y;
            const n = if (x.isPointer()) y else x;
            if (!x.isPointer() and a.op == .sub) {
                if (x == .number) c.report(.{ .at = at, .problem = .pointer_arithmetic, .reg = a.src.reg });
                return .other;
            }
            const by: i64 = switch (n) {
                .number => |v| @bitCast(v orelse return .other),
                else => return .other,
            };
            const delta = std.math.cast(i24, if (a.op == .sub) 0 -% by else by) orelse return .other;
            switch (p) {
                .stack => |o| return .{ .stack = std.math.cast(i24, o +| delta) orelse return .other },
                .packet => |o| return .{ .packet = std.math.cast(i24, o +| delta) orelse return .other },
                .context => return if (delta == 0) p else .other,
                else => return .other,
            }
        }
        if (a.wide and x == .value_or_null) c.report(.{ .at = at, .problem = .maybe_null, .reg = a.dst });
        // Nothing else on a pointer gets this far.
        if (!a.wide or (a.op != .add and a.op != .sub) or (x == .number and y == .number)) return unknown;
        return .other;
    }

    fn contextField(c: *const Checker, off: i16, size: insn.Size) Value {
        if (size != .w) return .other;
        const data: i16, const data_end: i16, const data_meta: i16 = switch (c.context) {
            .xdp => .{ 0, 4, 8 },
            .skb => .{ 76, 80, 140 },
            .other => return .other,
        };
        if (off == data) return .{ .packet = 0 };
        if (off == data_end) return .packet_end;
        return if (off == data_meta) .other else .{ .number = null };
    }

    fn access(c: *Checker, s: *const State, at: u32, r: Reg, base: Value, off: i16, size: insn.Size, writes: bool) void {
        const bytes: i32 = size.bytes();
        switch (base) {
            .number => c.report(.{ .at = at, .problem = .not_a_pointer, .reg = r }),
            .value_or_null => c.report(.{ .at = at, .problem = .maybe_null, .reg = r }),
            .packet_end => c.report(.{ .at = at, .problem = .packet_bounds, .reg = r }),
            .packet_stale => c.report(.{ .at = at, .problem = .packet_moved, .reg = r }),
            .stack => |o| {
                const from = o + off;
                if (from < -512 or from + bytes > 0) {
                    c.report(.{ .at = at, .problem = .stack_bounds, .reg = r });
                } else if (@mod(from, bytes) != 0) c.report(.{ .at = at, .problem = .stack_alignment, .reg = r });
            },
            .packet => |o| {
                const from = o + off;
                if (from < 0 or from + bytes > s.proven_best) {
                    c.report(.{ .at = at, .problem = .packet_bounds, .reg = r });
                } else if (from + bytes > s.proven) c.report(.{ .at = at, .problem = .packet_bounds, .reg = r, .certain = false });
            },
            .context => if (c.context == .xdp) {
                if (off < 0 or off + bytes > 24) {
                    c.report(.{ .at = at, .problem = .context_bounds, .reg = r });
                } else if (writes) c.report(.{ .at = at, .problem = .context_write, .reg = r });
            },
            else => {},
        }
    }
};

const Jump = @FieldType(Op, "jump");

/// Which way the branch goes, if both sides are known numbers.
fn decided(s: *const State, j: Jump) ?bool {
    const x = s.get(j.dst);
    const y: Value = switch (j.src) {
        .reg => |r| s.get(r),
        .imm => |v| .{ .number = @bitCast(@as(i64, v)) },
    };
    if (x != .number or y != .number) return null;
    return @import("interp.zig").compare(j.wide, j.cond, x.number orelse return null, y.number orelse return null);
}

/// What the branch tells: a pointer from a lookup is null or not, and how long the packet is.
fn refine(s: *State, j: Jump, taken: bool) void {
    if (!j.wide) return;
    const x = s.get(j.dst);
    switch (j.src) {
        .imm => |v| if (v == 0 and x == .value_or_null and (j.cond == .eq or j.cond == .ne)) {
            const is_null = taken == (j.cond == .eq);
            for (&s.regs) |*r| if (std.meta.eql(r.*, x)) {
                r.* = if (is_null) .{ .number = 0 } else .value;
            };
        },
        .reg => |r| {
            const y = s.get(r);
            // As "packet < end" or "packet <= end".
            const flipped = x == .packet_end and y == .packet;
            if (!flipped and !(x == .packet and y == .packet_end)) return;
            const o = if (flipped) y.packet else x.packet;
            const Order = enum { lt, le, gt, ge };
            var is: Order = switch (j.cond) {
                .lt => .lt,
                .le => .le,
                .gt => .gt,
                .ge => .ge,
                else => return,
            };
            if (!taken) is = switch (is) {
                .lt => .ge,
                .le => .gt,
                .gt => .le,
                .ge => .lt,
            };
            if (flipped) is = switch (is) {
                .lt => .gt,
                .le => .ge,
                .gt => .lt,
                .ge => .le,
            };
            const bytes: i32 = switch (is) {
                .le => o,
                .lt => o +| 1,
                else => return,
            };
            const n = std.math.cast(u16, bytes) orelse return;
            s.proven = @max(s.proven, n);
            s.proven_best = @max(s.proven_best, n);
        },
    }
}
