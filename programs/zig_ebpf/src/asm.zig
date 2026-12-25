//! The assembler: text in the syntax of LLVM's BPF backend to instructions.
//!
//! Statements end at a new line or ";". "//" and "#" start a comment. Beyond LLVM: labels
//! can have any name, helpers are called by name, and "map_fd(N)" and its relatives name what
//! a 64-bit immediate stands for. A number that does not fit is an error, not cut off.

const std = @import("std");
const insn = @import("insn.zig");
const disasm = @import("disasm.zig");
const Insn = insn.Insn;
const Op = insn.Op;
const Reg = insn.Reg;
const Allocator = std.mem.Allocator;

/// What Linux accepts in one program.
pub const max_insns = 1_000_000;

pub const Problem = enum {
    expected_statement,
    expected_register,
    expected_number,
    expected_operator,
    expected_condition,
    expected_type,
    expected_target,
    expected_end,
    expected_punctuation,
    expected_keyword,
    mixed_width,
    no_such_register,
    number_too_large,
    not_64_bit,
    wrong_width,
    same_register,
    must_be_r0,
    must_be_w0,
    unknown_helper,
    label_twice,
    label_unknown,
    jump_too_far,
    too_many_insns,

    pub fn text(p: Problem) []const u8 {
        return switch (p) {
            .expected_statement => "expected an instruction or a label",
            .expected_register => "expected a register, r0 to r10 or w0 to w10",
            .expected_number => "expected a number",
            .expected_operator => "expected an operator such as = or +=",
            .expected_condition => "expected a comparison such as == or s<",
            .expected_type => "expected u8, u16, u32 or u64, or s8, s16 or s32 where the sign is extended",
            .expected_target => "expected a label or a distance such as +3",
            .expected_end => "expected the end of the statement",
            .expected_punctuation => "expected a parenthesis, bracket, comma or * here",
            .expected_keyword => "expected another word here",
            .mixed_width => "64-bit (r) and 32-bit (w) registers are mixed",
            .no_such_register => "there is no such register; they go from 0 to 10",
            .number_too_large => "the number does not fit in this field",
            .not_64_bit => "this takes a 64-bit register (r)",
            .wrong_width => "the register's width does not go with the size in memory",
            .same_register => "both registers have to be the same one here",
            .must_be_r0 => "this instruction works with r0 only",
            .must_be_w0 => "this instruction works with w0 only",
            .unknown_helper => "there is no helper with this name",
            .label_twice => "this label is defined twice",
            .label_unknown => "this label is not defined",
            .jump_too_far => "the target is more than 32767 instructions away; gotol reaches further",
            .too_many_insns => "a program can have 1,000,000 instructions at most",
        };
    }
};

/// Where and why `assemble` failed. Line and column count from 1, columns in bytes.
pub const Report = struct {
    line: u32 = 0,
    column: u32 = 0,
    problem: Problem = .expected_statement,
};

pub const Program = struct {
    insns: []Insn,
    /// The source line of each instruction.
    lines: []u32,

    pub fn deinit(p: *Program, gpa: Allocator) void {
        gpa.free(p.insns);
        gpa.free(p.lines);
        p.* = undefined;
    }
};

pub const Error = error{ Syntax, OutOfMemory };

pub fn assemble(gpa: Allocator, source: []const u8, report: *Report) Error!Program {
    var a: Assembler = .{ .gpa = gpa, .s = source, .report = report };
    defer a.labels.deinit(gpa);
    defer a.fixes.deinit(gpa);
    errdefer a.out.deinit(gpa);
    errdefer a.lines.deinit(gpa);
    while (a.i < a.s.len) try a.statement();
    for (a.fixes.items) |f| try a.fix(f);
    const insns = try a.out.toOwnedSlice(gpa);
    errdefer gpa.free(insns);
    return .{ .insns = insns, .lines = try a.lines.toOwnedSlice(gpa) };
}

const Wreg = struct { r: Reg, wide: bool };

const Assembler = struct {
    gpa: Allocator,
    s: []const u8,
    i: usize = 0,
    line: u32 = 1,
    line_start: usize = 0,
    report: *Report,
    out: std.ArrayList(Insn) = .empty,
    lines: std.ArrayList(u32) = .empty,
    labels: std.StringHashMapUnmanaged(usize) = .empty,
    fixes: std.ArrayList(Fix) = .empty,

    const Fix = struct {
        at: usize,
        name: []const u8,
        line: u32,
        column: u32,
        field: enum { off, imm },
    };

    fn failAt(a: *Assembler, at: usize, p: Problem) error{Syntax} {
        a.report.* = .{ .line = a.line, .column = @intCast(at - a.line_start + 1), .problem = p };
        return error.Syntax;
    }

    fn fail(a: *Assembler, p: Problem) error{Syntax} {
        a.blank();
        return a.failAt(a.i, p);
    }

    fn blank(a: *Assembler) void {
        while (a.i < a.s.len and (a.s[a.i] == ' ' or a.s[a.i] == '\t' or a.s[a.i] == '\r')) a.i += 1;
    }

    /// Whether the statement ends here, a comment included.
    fn atEnd(a: *Assembler) bool {
        a.blank();
        const rest = a.s[a.i..];
        return rest.len == 0 or rest[0] == '\n' or rest[0] == ';' or rest[0] == '#' or std.mem.startsWith(u8, rest, "//");
    }

    fn end(a: *Assembler) Error!void {
        if (!a.atEnd()) return a.fail(.expected_end);
    }

    /// Skips spaces, then `text` if it is next. Not for words: see `word`.
    fn eat(a: *Assembler, text: []const u8) bool {
        a.blank();
        if (!std.mem.startsWith(u8, a.s[a.i..], text)) return false;
        a.i += text.len;
        return true;
    }

    fn want(a: *Assembler, text: []const u8) Error!void {
        if (!a.eat(text)) return a.fail(.expected_punctuation);
    }

    fn isWord(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '$';
    }

    fn peekWord(a: *Assembler) []const u8 {
        a.blank();
        var e = a.i;
        while (e < a.s.len and isWord(a.s[e])) e += 1;
        return a.s[a.i..e];
    }

    fn word(a: *Assembler, text: []const u8) bool {
        if (!std.mem.eql(u8, a.peekWord(), text)) return false;
        a.i += text.len;
        return true;
    }

    fn parseReg(w: []const u8) ?Wreg {
        if (w.len < 2 or w.len > 3 or (w[0] != 'r' and w[0] != 'w')) return null;
        const n = std.fmt.parseInt(u8, w[1..], 10) catch return null;
        if (n > 10 or (w.len == 3 and n != 10) or !std.ascii.isDigit(w[1])) return null;
        return .{ .r = @enumFromInt(n), .wide = w[0] == 'r' };
    }

    fn peekReg(a: *Assembler) ?Wreg {
        return parseReg(a.peekWord());
    }

    fn reg(a: *Assembler) Error!Wreg {
        const w = a.peekWord();
        const r = parseReg(w) orelse {
            const like = w.len > 1 and (w[0] == 'r' or w[0] == 'w') and std.ascii.isDigit(w[1]);
            return a.fail(if (like) .no_such_register else .expected_register);
        };
        a.i += w.len;
        return r;
    }

    fn wideReg(a: *Assembler) Error!Reg {
        a.blank();
        const at = a.i;
        const r = try a.reg();
        if (!r.wide) return a.failAt(at, .not_64_bit);
        return r.r;
    }

    /// The value of a decimal or hexadecimal number with an optional sign.
    fn number(a: *Assembler) Error!i128 {
        a.blank();
        const at = a.i;
        const minus = a.eat("-");
        if (!minus) _ = a.eat("+");
        const w = a.peekWord();
        if (w.len == 0 or !std.ascii.isDigit(w[0])) return a.fail(.expected_number);
        const is_hex = w.len > 2 and w[0] == '0' and (w[1] == 'x' or w[1] == 'X');
        const digits = if (is_hex) w[2..] else w;
        for (digits) |c| if (!(if (is_hex) std.ascii.isHex(c) else std.ascii.isDigit(c))) return a.fail(.expected_number);
        const v = std.fmt.parseInt(u64, digits, if (is_hex) 16 else 10) catch return a.failAt(at, .number_too_large);
        a.i += w.len;
        return if (minus) -@as(i128, v) else v;
    }

    fn numberIn(a: *Assembler, lo: i128, hi: i128) Error!i128 {
        a.blank();
        const at = a.i;
        const v = try a.number();
        if (v < lo or v > hi) return a.failAt(at, .number_too_large);
        return v;
    }

    /// 64-bit operations extend the sign of their immediate, so there 0xffffffff is refused:
    /// it would mean -1.
    fn imm(a: *Assembler, wide: bool) Error!i32 {
        const v = try a.numberIn(std.math.minInt(i32), if (wide) std.math.maxInt(i32) else std.math.maxInt(u32));
        return @bitCast(@as(u32, @truncate(@as(u128, @bitCast(v)))));
    }

    fn operand(a: *Assembler, wide: bool) Error!insn.Operand {
        const w = a.peekWord();
        if (w.len != 0 and !std.ascii.isDigit(w[0])) {
            const at = a.i;
            const r = try a.reg();
            if (r.wide != wide) return a.failAt(at, .mixed_width);
            return .{ .reg = r.r };
        }
        return .{ .imm = try a.imm(wide) };
    }

    fn emit(a: *Assembler, op: Op) Error!void {
        const e = insn.encode(op);
        for (e.slice()) |i| {
            if (a.out.items.len >= max_insns) return a.fail(.too_many_insns);
            try a.out.append(a.gpa, i);
            try a.lines.append(a.gpa, a.line);
        }
    }

    fn statement(a: *Assembler) Error!void {
        a.blank();
        if (a.atEnd()) return a.next();
        const w = a.peekWord();
        const start = a.i;
        // A label stands before a statement, or alone.
        if (w.len != 0) {
            a.i += w.len;
            if (a.eat(":")) {
                const g = try a.labels.getOrPut(a.gpa, w);
                if (g.found_existing) return a.failAt(start, .label_twice);
                g.value_ptr.* = a.out.items.len;
                return;
            }
            a.i = start;
        }
        try a.instruction(w);
        try a.end();
        a.next();
    }

    /// Past the end of the statement, which is here.
    fn next(a: *Assembler) void {
        if (a.i < a.s.len and a.s[a.i] == ';') {
            a.i += 1;
            return;
        }
        while (a.i < a.s.len and a.s[a.i] != '\n') a.i += 1;
        if (a.i < a.s.len) {
            a.i += 1;
            a.line +|= 1;
            a.line_start = a.i;
        }
    }

    fn instruction(a: *Assembler, w: []const u8) Error!void {
        const Word = enum { exit, goto, gotol, call, @"if", lock, store_release, @".insn" };
        if (std.meta.stringToEnum(Word, w)) |known| {
            a.i += w.len;
            switch (known) {
                .exit => return a.emit(.exit),
                .goto => return a.target(.off, .{ .goto = .{ .off = 0 } }),
                .gotol => return a.target(.imm, .{ .goto = .{ .off = 0, .long = true } }),
                .call => return a.call(),
                .@"if" => return a.jump(),
                .lock => return a.lock(),
                .store_release => return a.storeRelease(),
                .@".insn" => return a.raw(),
            }
        }
        if (w.len == 0) {
            if (a.eat("*")) return a.store();
            return a.fail(.expected_statement);
        }
        if (parseReg(w) == null and !(w.len > 1 and (w[0] == 'r' or w[0] == 'w') and std.ascii.isDigit(w[1]))) return a.fail(.expected_statement);
        const at = a.i;
        const dst = try a.reg();
        return a.assign(dst, at);
    }

    /// ".insn" and the eight bytes in hexadecimal.
    fn raw(a: *Assembler) Error!void {
        const w = a.peekWord();
        var b: [8]u8 = undefined;
        if (w.len != 16) return a.fail(.expected_number);
        _ = std.fmt.hexToBytes(&b, w) catch return a.fail(.expected_number);
        a.i += w.len;
        if (a.out.items.len >= max_insns) return a.fail(.too_many_insns);
        try a.out.append(a.gpa, .fromBytes(&b));
        try a.lines.append(a.gpa, a.line);
    }

    /// A label, or a distance with its sign. `op` gets it in `field`.
    fn target(a: *Assembler, field: @FieldType(Fix, "field"), op: Op) Error!void {
        a.blank();
        const w = a.peekWord();
        const at = a.out.items.len;
        const column = a.i;
        var distance: i32 = 0;
        if (w.len != 0 and !std.ascii.isDigit(w[0])) {
            try a.fixes.append(a.gpa, .{ .at = at, .name = w, .line = a.line, .column = @intCast(a.i - a.line_start + 1), .field = field });
            a.i += w.len;
        } else {
            if (a.i >= a.s.len or (a.s[a.i] != '+' and a.s[a.i] != '-')) return a.fail(.expected_target);
            const v = try a.number();
            distance = if (field == .off)
                std.math.cast(i16, v) orelse return a.failAt(column, .number_too_large)
            else
                std.math.cast(i32, v) orelse return a.failAt(column, .number_too_large);
        }
        try a.emit(op);
        a.setTarget(at, field, distance);
    }

    fn setTarget(a: *Assembler, at: usize, field: @FieldType(Fix, "field"), distance: i32) void {
        const i = &a.out.items[at];
        switch (field) {
            .off => i.off = @intCast(distance),
            .imm => i.imm = distance,
        }
    }

    fn fix(a: *Assembler, f: Fix) Error!void {
        a.report.* = .{ .line = f.line, .column = f.column, .problem = .label_unknown };
        const to = a.labels.get(f.name) orelse return error.Syntax;
        // Both are at most max_insns.
        const distance = @as(i32, @intCast(to)) - @as(i32, @intCast(f.at)) - 1;
        if (f.field == .off and std.math.cast(i16, distance) == null) {
            a.report.problem = .jump_too_far;
            return error.Syntax;
        }
        a.setTarget(f.at, f.field, distance);
    }

    fn call(a: *Assembler) Error!void {
        a.blank();
        const w = a.peekWord();
        const sign = a.i < a.s.len and (a.s[a.i] == '+' or a.s[a.i] == '-');
        if (std.mem.startsWith(u8, w, "bpf_")) {
            const h = std.meta.stringToEnum(disasm.Helper, w[4..]) orelse return a.fail(.unknown_helper);
            a.i += w.len;
            return a.emit(.{ .call = .{ .kind = .helper, .imm = @intFromEnum(h) } });
        }
        if (std.mem.eql(u8, w, "helper") and a.i + w.len < a.s.len and a.s[a.i + w.len] == '(') {
            a.i += w.len + 1;
            const id = try a.imm(true);
            try a.want(")");
            return a.emit(.{ .call = .{ .kind = .helper, .imm = id } });
        }
        if (std.mem.eql(u8, w, "kfunc")) {
            a.i += w.len;
            try a.want("(");
            const id = try a.imm(true);
            const off: i16 = if (a.eat(",")) @intCast(try a.numberIn(std.math.minInt(i16), std.math.maxInt(i16))) else 0;
            try a.want(")");
            return a.emit(.{ .call = .{ .kind = .kfunc, .imm = id, .off = off } });
        }
        if (sign or (w.len != 0 and !std.ascii.isDigit(w[0]))) return a.target(.imm, .{ .call = .{ .kind = .local, .imm = 0 } });
        return a.emit(.{ .call = .{ .kind = .helper, .imm = try a.imm(true) } });
    }

    fn jump(a: *Assembler) Error!void {
        const dst = try a.reg();
        const cond = try a.condition();
        const src = try a.operand(dst.wide);
        if (!a.word("goto")) return a.fail(.expected_keyword);
        return a.target(.off, .{ .jump = .{ .wide = dst.wide, .cond = cond, .dst = dst.r, .src = src, .off = 0 } });
    }

    fn condition(a: *Assembler) Error!insn.Cond {
        // Longer ones first.
        const all = [_]insn.Cond{ .sge, .sle, .sgt, .slt, .eq, .ne, .ge, .le, .gt, .lt, .set };
        for (all) |c| if (a.eat(disasm.condText(c))) return c;
        return a.fail(.expected_condition);
    }

    const Type = struct { size: insn.Size, signed: bool };

    /// "(u32 *)", with the opening parenthesis.
    fn pointerType(a: *Assembler) Error!Type {
        try a.want("(");
        const w = a.peekWord();
        const Name = enum { u8, u16, u32, u64, s8, s16, s32 };
        const t: Type = switch (std.meta.stringToEnum(Name, w) orelse return a.fail(.expected_type)) {
            .u8 => .{ .size = .b, .signed = false },
            .u16 => .{ .size = .h, .signed = false },
            .u32 => .{ .size = .w, .signed = false },
            .u64 => .{ .size = .dw, .signed = false },
            .s8 => .{ .size = .b, .signed = true },
            .s16 => .{ .size = .h, .signed = true },
            .s32 => .{ .size = .w, .signed = true },
        };
        a.i += w.len;
        try a.want("*");
        try a.want(")");
        return t;
    }

    fn unsignedType(a: *Assembler) Error!insn.Size {
        a.blank();
        const at = a.i;
        const t = try a.pointerType();
        if (t.signed) return a.failAt(at, .expected_type);
        return t.size;
    }

    const Place = struct { base: Reg, off: i16 };

    /// "r1 + 8", "r1 - 8" or "r1".
    fn place(a: *Assembler) Error!Place {
        const base = try a.wideReg();
        a.blank();
        const has = a.i < a.s.len and (a.s[a.i] == '+' or a.s[a.i] == '-');
        const off: i16 = if (has) @intCast(try a.numberIn(std.math.minInt(i16), std.math.maxInt(i16))) else 0;
        return .{ .base = base, .off = off };
    }

    fn placeInParens(a: *Assembler) Error!Place {
        try a.want("(");
        const p = try a.place();
        try a.want(")");
        return p;
    }

    /// A register to store in this size. 64 bits need r; the lower part of a smaller one is the
    /// same in r and w.
    fn sized(a: *Assembler, size: insn.Size) Error!Reg {
        a.blank();
        const at = a.i;
        const r = try a.reg();
        if (size == .dw and !r.wide) return a.failAt(at, .wrong_width);
        return r.r;
    }

    /// After the first "*" of "*(u32 *)(r1 + 4) = ...".
    fn store(a: *Assembler) Error!void {
        const size = try a.unsignedType();
        const p = try a.placeInParens();
        if (!a.eat("=")) return a.fail(.expected_operator);
        const src: insn.Operand = if (std.ascii.isAlphabetic(if (a.peekWord().len != 0) a.peekWord()[0] else ' '))
            .{ .reg = try a.sized(size) }
        else
            .{ .imm = try a.imm(size == .dw) };
        return a.emit(.{ .store = .{ .size = size, .dst = p.base, .off = p.off, .src = src } });
    }

    fn atomicSize(a: *Assembler) Error!insn.Size {
        a.blank();
        const at = a.i;
        const size = try a.unsignedType();
        if (size != .w and size != .dw) return a.failAt(at, .expected_type);
        return size;
    }

    fn atomicReg(a: *Assembler, size: insn.Size) Error!Reg {
        a.blank();
        const at = a.i;
        const r = try a.reg();
        if (r.wide != (size == .dw)) return a.failAt(at, .wrong_width);
        return r.r;
    }

    fn lock(a: *Assembler) Error!void {
        try a.want("*");
        const size = try a.atomicSize();
        const p = try a.placeInParens();
        const op: insn.AtomicOp = if (a.eat("+=")) .add else if (a.eat("|=")) .@"or" else if (a.eat("&=")) .@"and" else if (a.eat("^=")) .xor else return a.fail(.expected_operator);
        const src = try a.atomicReg(size);
        return a.emit(.{ .atomic = .{ .size = size, .op = op, .dst = p.base, .off = p.off, .src = src } });
    }

    fn storeRelease(a: *Assembler) Error!void {
        try a.want("(");
        const size = try a.unsignedType();
        const p = try a.placeInParens();
        try a.want(",");
        const src = try a.sized(size);
        try a.want(")");
        return a.emit(.{ .store_release = .{ .size = size, .dst = p.base, .off = p.off, .src = src } });
    }

    fn assign(a: *Assembler, dst: Wreg, at: usize) Error!void {
        const ops = [_]insn.AluOp{ .arsh, .sdiv, .smod, .lsh, .rsh, .add, .sub, .mul, .div, .mod, .@"or", .@"and", .xor };
        for (ops) |op| if (a.eat(disasm.aluText(op))) {
            return a.emit(.{ .alu = .{ .wide = dst.wide, .op = op, .dst = dst.r, .src = try a.operand(dst.wide) } });
        };
        if (!a.eat("=")) return a.fail(.expected_operator);

        if (a.eat("*")) return a.loadOrPacket(dst, at);
        a.blank();
        // "-r1", not "-1".
        if (a.i + 1 < a.s.len and a.s[a.i] == '-' and std.ascii.isAlphabetic(a.s[a.i + 1])) {
            a.i += 1;
            const from = a.i;
            if (!std.meta.eql(try a.reg(), dst)) return a.failAt(from, .same_register);
            return a.emit(.{ .neg = .{ .wide = dst.wide, .dst = dst.r } });
        }
        if (a.eat("(")) return a.signExtend(dst);

        const w = a.peekWord();
        if (w.len == 0 or std.ascii.isDigit(w[0])) return a.moveNumber(dst, at);
        if (parseReg(w) == null) if (std.meta.stringToEnum(Function, w)) |f| {
            a.i += w.len;
            return a.function(f, dst, at);
        };
        return a.emit(.{ .alu = .{ .wide = dst.wide, .op = .mov, .dst = dst.r, .src = try a.operand(dst.wide) } });
    }

    fn moveNumber(a: *Assembler, dst: Wreg, at: usize) Error!void {
        a.blank();
        const start = a.i;
        const v = try a.number();
        if (a.word("ll")) {
            if (!dst.wide) return a.failAt(at, .not_64_bit);
            if (v < std.math.minInt(i64) or v > std.math.maxInt(u64)) return a.failAt(start, .number_too_large);
            const bits: u64 = @truncate(@as(u128, @bitCast(v)));
            return a.emit(.{ .ld64 = .{ .dst = dst.r, .kind = .value, .value = bits } });
        }
        a.i = start;
        return a.emit(.{ .alu = .{ .wide = dst.wide, .op = .mov, .dst = dst.r, .src = .{ .imm = try a.imm(dst.wide) } } });
    }

    fn signExtend(a: *Assembler, dst: Wreg) Error!void {
        const bits: u8 = if (a.word("s8")) 8 else if (a.word("s16")) 16 else if (dst.wide and a.word("s32")) 32 else return a.fail(.expected_type);
        try a.want(")");
        a.blank();
        const from = a.i;
        const src = try a.reg();
        if (src.wide != dst.wide) return a.failAt(from, .mixed_width);
        return a.emit(.{ .movsx = .{ .wide = dst.wide, .bits = bits, .dst = dst.r, .src = src.r } });
    }

    fn loadOrPacket(a: *Assembler, dst: Wreg, at: usize) Error!void {
        a.blank();
        const type_at = a.i;
        const t = try a.pointerType();
        if (a.word("skb")) {
            if (t.signed or t.size == .dw) return a.failAt(type_at, .expected_type);
            if (dst.r != .r0) return a.failAt(at, .must_be_r0);
            try a.want("[");
            var index: ?Reg = null;
            var v: i32 = 0;
            if (a.peekReg() != null) {
                index = try a.wideReg();
                a.blank();
                if (a.i < a.s.len and (a.s[a.i] == '+' or a.s[a.i] == '-')) v = try a.imm(true);
            } else v = try a.imm(true);
            try a.want("]");
            return a.emit(.{ .packet = .{ .size = t.size, .index = index, .imm = v } });
        }
        if ((t.signed or t.size == .dw) and !dst.wide) return a.failAt(at, .not_64_bit);
        const p = try a.placeInParens();
        return a.emit(.{ .load = .{ .size = t.size, .signed = t.signed, .dst = dst.r, .src = p.base, .off = p.off } });
    }

    const Function = enum {
        be16,
        be32,
        be64,
        le16,
        le32,
        le64,
        bswap16,
        bswap32,
        bswap64,
        atomic_fetch_add,
        atomic_fetch_or,
        atomic_fetch_and,
        atomic_fetch_xor,
        xchg_64,
        xchg32_32,
        cmpxchg_64,
        cmpxchg32_32,
        load_acquire,
        map_fd,
        map_fd_value,
        map_idx,
        map_idx_value,
        var_addr,
        code_addr,
    };

    fn function(a: *Assembler, f: Function, dst: Wreg, at: usize) Error!void {
        switch (f) {
            .be16, .be32, .be64, .le16, .le32, .le64, .bswap16, .bswap32, .bswap64 => {
                a.blank();
                const from = a.i;
                if (!std.meta.eql(try a.reg(), dst)) return a.failAt(from, .same_register);
                if (!dst.wide) return a.failAt(at, .not_64_bit);
                return a.emit(.{ .swap = .{
                    .kind = switch (f) {
                        .be16, .be32, .be64 => .be,
                        .le16, .le32, .le64 => .le,
                        else => .swap,
                    },
                    .bits = switch (f) {
                        .be16, .le16, .bswap16 => 16,
                        .be32, .le32, .bswap32 => 32,
                        else => 64,
                    },
                    .dst = dst.r,
                } });
            },
            .atomic_fetch_add, .atomic_fetch_or, .atomic_fetch_and, .atomic_fetch_xor => {
                try a.want("(");
                const size = try a.atomicSize();
                const p = try a.placeInParens();
                const op: insn.AtomicOp = switch (f) {
                    .atomic_fetch_add => .fetch_add,
                    .atomic_fetch_or => .fetch_or,
                    .atomic_fetch_and => .fetch_and,
                    else => .fetch_xor,
                };
                return a.atomicTail(size, op, p, dst, at);
            },
            .xchg_64, .xchg32_32, .cmpxchg_64, .cmpxchg32_32 => {
                const size: insn.Size = if (f == .xchg_64 or f == .cmpxchg_64) .dw else .w;
                try a.want("(");
                const p = try a.place();
                if (f == .xchg_64 or f == .xchg32_32) return a.atomicTail(size, .xchg, p, dst, at);
                const zero: Problem = if (size == .dw) .must_be_r0 else .must_be_w0;
                const accumulator: Wreg = .{ .r = .r0, .wide = size == .dw };
                if (!std.meta.eql(dst, accumulator)) return a.failAt(at, zero);
                try a.want(",");
                a.blank();
                const from = a.i;
                if (!std.meta.eql(try a.reg(), accumulator)) return a.failAt(from, zero);
                try a.want(",");
                const src = try a.atomicReg(size);
                try a.want(")");
                return a.emit(.{ .atomic = .{ .size = size, .op = .cmpxchg, .dst = p.base, .off = p.off, .src = src } });
            },
            .load_acquire => {
                try a.want("(");
                const size = try a.unsignedType();
                if (size == .dw and !dst.wide) return a.failAt(at, .wrong_width);
                const p = try a.placeInParens();
                try a.want(")");
                return a.emit(.{ .load_acquire = .{ .size = size, .dst = dst.r, .src = p.base, .off = p.off } });
            },
            .map_fd, .map_fd_value, .map_idx, .map_idx_value, .var_addr, .code_addr => {
                if (!dst.wide) return a.failAt(at, .not_64_bit);
                return a.pseudo(f, dst.r);
            },
        }
    }

    /// ", r2)" at the end of an atomic that puts the old value where the operand was.
    fn atomicTail(a: *Assembler, size: insn.Size, op: insn.AtomicOp, p: Place, dst: Wreg, at: usize) Error!void {
        try a.want(",");
        a.blank();
        const from = a.i;
        const src = try a.atomicReg(size);
        if (dst.r != src) return a.failAt(from, .same_register);
        if (dst.wide != (size == .dw)) return a.failAt(at, .wrong_width);
        try a.want(")");
        return a.emit(.{ .atomic = .{ .size = size, .op = op, .dst = p.base, .off = p.off, .src = src } });
    }

    fn u32Value(a: *Assembler) Error!u32 {
        return @intCast(try a.numberIn(0, std.math.maxInt(u32)));
    }

    fn pseudo(a: *Assembler, f: Function, dst: Reg) Error!void {
        try a.want("(");
        if (f == .code_addr) {
            try a.target(.imm, .{ .ld64 = .{ .dst = dst, .kind = .code_addr, .value = 0 } });
            return a.want(")");
        }
        const lo = try a.u32Value();
        var hi: u32 = 0;
        if (f == .var_addr and a.eat(",")) hi = try a.u32Value();
        try a.want(")");
        if ((f == .map_fd_value or f == .map_idx_value) and a.eat("+")) hi = try a.u32Value();
        const kind: Op.Ld64 = switch (f) {
            .map_fd => .map_fd,
            .map_fd_value => .map_fd_value,
            .map_idx => .map_idx,
            .map_idx_value => .map_idx_value,
            else => .var_addr,
        };
        return a.emit(.{ .ld64 = .{ .dst = dst, .kind = kind, .value = @as(u64, hi) << 32 | lo } });
    }
};
