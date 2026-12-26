//! Module validation, by the algorithm in the appendix of the WebAssembly Core
//! Specification 2.0 (without SIMD), and the jump table the interpreter follows.
//!
//! The interpreter checks neither types nor indices: a module that has not been
//! through here must not run. `binary.parse` is the only maker of a Module and
//! always calls `module`.

const std = @import("std");
const types = @import("types.zig");
const binary = @import("binary.zig");
const opcodes = @import("opcodes.zig");

const ValType = types.ValType;
const FuncType = types.FuncType;
const Module = binary.Module;
const Reader = binary.Reader;

pub const Error = error{
    TypeMismatch,
    UnknownType,
    UnknownFunction,
    UnknownTable,
    UnknownMemory,
    UnknownGlobal,
    UnknownLocal,
    UnknownLabel,
    UnknownElement,
    UnknownData,
    ImmutableGlobal,
    InvalidAlignment,
    InvalidConstExpr,
    InvalidStart,
    InvalidCode,
    DuplicateExport,
    UndeclaredReference,
    DataCountRequired,
    MultipleMemories,
    FunctionTooComplex,
    OutOfMemory,
};

/// Where a branch goes. The interpreter keeps a cursor into the function's
/// jumps that moves in step with its position in the code.
pub const Jump = struct {
    /// Offset in the body.
    pc: u32,
    /// The cursor's place there.
    cursor: u32,
    /// Values carried to the target.
    arity: u32,
    /// Operand height under them there, counted from the frame's first operand.
    height: u32,
};

const no_patch = std.math.maxInt(u32);

pub fn module(m: *Module, allocator: std.mem.Allocator) Error!void {
    for (m.imports) |imp| switch (imp.desc) {
        .func => |t| if (t >= m.types.len) return error.UnknownType,
        else => {},
    };
    for (m.func_types) |t| if (t >= m.types.len) return error.UnknownType;
    if (m.mems.len > 1) return error.MultipleMemories;

    var declared = try std.DynamicBitSetUnmanaged.initEmpty(allocator, m.funcs.len);
    defer declared.deinit(allocator);

    for (m.globals) |g| try constExpr(m, g.init, g.type.val_type, &declared);

    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(allocator);
    try names.ensureTotalCapacity(allocator, @intCast(m.exports.len));
    for (m.exports) |e| {
        if (names.getOrPutAssumeCapacity(e.name).found_existing) return error.DuplicateExport;
        switch (e.desc.kind) {
            .func => {
                if (e.desc.idx >= m.funcs.len) return error.UnknownFunction;
                declared.set(e.desc.idx);
            },
            .table => if (e.desc.idx >= m.tables_all.len) return error.UnknownTable,
            .mem => if (e.desc.idx >= m.mems.len) return error.UnknownMemory,
            .global => if (e.desc.idx >= m.globals_all.len) return error.UnknownGlobal,
        }
    }

    if (m.start) |f| {
        if (f >= m.funcs.len) return error.UnknownFunction;
        const t = m.types[m.funcs[f]];
        if (t.params.len != 0 or t.results.len != 0) return error.InvalidStart;
    }

    for (m.elements) |e| {
        switch (e.init) {
            .funcs => |list| for (list) |f| {
                if (f >= m.funcs.len) return error.UnknownFunction;
                declared.set(f);
            },
            .exprs => |list| for (list) |x| try constExpr(m, x.instrs, e.type, &declared),
        }
        switch (e.mode) {
            .active => |a| {
                if (a.table_idx >= m.tables_all.len) return error.UnknownTable;
                if (m.tables_all[a.table_idx].elem_type != e.type) return error.TypeMismatch;
                try constExpr(m, a.offset.instrs, .i32, &declared);
            },
            .passive, .declarative => {},
        }
    }

    for (m.datas) |d| switch (d.mode) {
        .active => |a| {
            if (a.mem_idx >= m.mems.len) return error.UnknownMemory;
            try constExpr(m, a.offset.instrs, .i32, &declared);
        },
        .passive => {},
    };

    var f: Function = .{ .m = m, .allocator = allocator, .declared = &declared };
    defer f.deinit();
    for (m.codes, m.func_types) |*code, t| try f.check(code, m.types[t]);
}

/// One constant instruction and `end`: with no operator among the constant
/// instructions of 2.0, any other length leaves a wrong number of values.
fn constExpr(m: *const Module, bytes: []const u8, want: ValType, declared: *std.DynamicBitSetUnmanaged) Error!void {
    var r = Reader.init(bytes);
    const op: opcodes.Opcode = @enumFromInt(r.readByte() catch return error.InvalidConstExpr);
    const got: ValType = switch (op) {
        .i32_const => blk: {
            _ = r.readI32() catch return error.InvalidConstExpr;
            break :blk .i32;
        },
        .i64_const => blk: {
            _ = r.readI64() catch return error.InvalidConstExpr;
            break :blk .i64;
        },
        .f32_const => blk: {
            _ = r.readBytes(4) catch return error.InvalidConstExpr;
            break :blk .f32;
        },
        .f64_const => blk: {
            _ = r.readBytes(8) catch return error.InvalidConstExpr;
            break :blk .f64;
        },
        .ref_null => r.readRefType() catch return error.InvalidConstExpr,
        .ref_func => blk: {
            const f = r.readU32() catch return error.InvalidConstExpr;
            if (f >= m.funcs.len) return error.UnknownFunction;
            declared.set(f);
            break :blk .funcref;
        },
        .global_get => blk: {
            const g = r.readU32() catch return error.InvalidConstExpr;
            // Only imported globals have a value while the module's own are made.
            if (g >= m.import_global_count) return error.UnknownGlobal;
            if (m.globals_all[g].mutable) return error.InvalidConstExpr;
            break :blk m.globals_all[g].val_type;
        },
        .end => return error.TypeMismatch,
        else => return error.InvalidConstExpr,
    };
    if (got != want) return error.TypeMismatch;
    const last = r.readByte() catch return error.InvalidConstExpr;
    if (last != @intFromEnum(opcodes.Opcode.end) or !r.isEof()) return error.TypeMismatch;
}

fn one(t: ValType) []const ValType {
    return switch (t) {
        inline else => |c| &[_]ValType{c},
    };
}

const Function = struct {
    m: *const Module,
    allocator: std.mem.Allocator,
    declared: *const std.DynamicBitSetUnmanaged,
    r: Reader = undefined,
    params: []const ValType = &.{},
    locals: []const Module.LocalDecl = &.{},
    /// null is a value of unknown type, in code that cannot be reached.
    vals: std.ArrayList(?ValType) = .empty,
    ctrls: std.ArrayList(Ctrl) = .empty,
    jumps: std.ArrayList(Jump) = .empty,
    max_height: u32 = 0,
    work: usize = 0,

    const Kind = enum { block, loop, @"if", @"else", function };

    const Ctrl = struct {
        kind: Kind,
        dead: bool = false,
        params: []const ValType,
        results: []const ValType,
        height: u32,
        /// A loop's first instruction, and the cursor there.
        pc: u32,
        cursor: u32,
        /// Jumps that wait for this block's `end`, linked through `Jump.pc`.
        patches: u32 = no_patch,
        /// The jump of an `if` whose condition is zero.
        skip: u32 = no_patch,

        fn label(c: *const Ctrl) []const ValType {
            return if (c.kind == .loop) c.params else c.results;
        }
    };

    fn deinit(f: *Function) void {
        f.vals.deinit(f.allocator);
        f.ctrls.deinit(f.allocator);
        f.jumps.deinit(f.allocator);
    }

    fn check(f: *Function, code: *Module.Code, t: FuncType) Error!void {
        f.r = Reader.init(code.body);
        f.params = t.params;
        f.locals = code.locals;
        f.vals.clearRetainingCapacity();
        f.ctrls.clearRetainingCapacity();
        f.jumps.clearRetainingCapacity();
        f.max_height = 0;
        // Types of a thousand values make two bytes of code cost thousands of
        // steps; real code needs a few steps for each byte.
        f.work = 1_000_000 + 100 * code.body.len;

        try f.enter(.function, &.{}, t.results);
        while (f.ctrls.items.len > 0) {
            if (f.r.isEof()) return error.InvalidCode;
            f.instruction() catch |e| return switch (e) {
                error.UnexpectedEof, error.InvalidLeb128, error.InvalidBlockType, error.InvalidValType, error.CountExceedsSection => error.InvalidCode,
                error.TooMany => error.FunctionTooComplex,
                else => |x| x,
            };
        }
        if (!f.r.isEof()) return error.InvalidCode;
        code.jumps = try f.allocator.dupe(Jump, f.jumps.items);
        code.max_height = f.max_height;
    }

    fn spend(f: *Function, n: usize) Error!void {
        if (n > f.work) return error.FunctionTooComplex;
        f.work -= n;
    }

    fn push(f: *Function, t: ?ValType) Error!void {
        try f.spend(1);
        try f.vals.append(f.allocator, t);
        f.max_height = @max(f.max_height, @as(u32, @intCast(f.vals.items.len)));
    }

    fn pushAll(f: *Function, list: []const ValType) Error!void {
        for (list) |t| try f.push(t);
    }

    fn popAny(f: *Function) Error!?ValType {
        try f.spend(1);
        const c = f.top();
        if (f.vals.items.len == c.height) return if (c.dead) null else error.TypeMismatch;
        return f.vals.pop().?;
    }

    fn pop(f: *Function, want: ValType) Error!void {
        const got = try f.popAny() orelse return;
        if (got != want) return error.TypeMismatch;
    }

    fn popAll(f: *Function, list: []const ValType) Error!void {
        var i = list.len;
        while (i > 0) {
            i -= 1;
            try f.pop(list[i]);
        }
    }

    fn top(f: *Function) *Ctrl {
        return &f.ctrls.items[f.ctrls.items.len - 1];
    }

    fn enter(f: *Function, kind: Kind, params: []const ValType, results: []const ValType) Error!void {
        try f.ctrls.append(f.allocator, .{
            .kind = kind,
            .params = params,
            .results = results,
            .height = @intCast(f.vals.items.len),
            .pc = @intCast(f.r.pos),
            .cursor = @intCast(f.jumps.items.len),
        });
        try f.pushAll(params);
    }

    /// The block's results are there and nothing else is.
    fn close(f: *Function) Error!void {
        try f.popAll(f.top().results);
        if (f.vals.items.len != f.top().height) return error.TypeMismatch;
    }

    fn dead(f: *Function) void {
        f.vals.shrinkRetainingCapacity(f.top().height);
        f.top().dead = true;
    }

    fn label(f: *Function, depth: u32) Error!*Ctrl {
        if (depth >= f.ctrls.items.len) return error.UnknownLabel;
        return &f.ctrls.items[f.ctrls.items.len - 1 - depth];
    }

    fn jump(f: *Function, to: *Ctrl) Error!void {
        const at: u32 = @intCast(f.jumps.items.len);
        const loop = to.kind == .loop;
        try f.jumps.append(f.allocator, .{
            .pc = if (loop) to.pc else to.patches,
            .cursor = to.cursor,
            .arity = @intCast(to.label().len),
            .height = to.height,
        });
        if (!loop) to.patches = at;
    }

    fn land(f: *Function, at: u32) void {
        f.jumps.items[at].pc = @intCast(f.r.pos);
        f.jumps.items[at].cursor = @intCast(f.jumps.items.len);
    }

    fn local(f: *Function, index: u32) Error!ValType {
        if (index < f.params.len) return f.params[index];
        const i = index - f.params.len;
        var lo: usize = 0;
        var hi = f.locals.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (i < f.locals[mid].end) hi = mid else lo = mid + 1;
        }
        return if (lo == f.locals.len) error.UnknownLocal else f.locals[lo].val_type;
    }

    fn table(f: *Function, index: u32) Error!ValType {
        if (index >= f.m.tables_all.len) return error.UnknownTable;
        return f.m.tables_all[index].elem_type;
    }

    fn memory(f: *Function) Error!void {
        if (f.m.mems.len == 0) return error.UnknownMemory;
    }

    fn memoryIndex(f: *Function) !void {
        if (try f.r.readByte() != 0) return error.InvalidCode;
        try f.memory();
    }

    fn memArg(f: *Function, natural: u32) !void {
        const alignment = try f.r.readU32();
        _ = try f.r.readU32();
        try f.memory();
        if (alignment > natural) return error.InvalidAlignment;
    }

    fn load(f: *Function, t: ValType, natural: u32) !void {
        try f.memArg(natural);
        try f.pop(.i32);
        try f.push(t);
    }

    fn store(f: *Function, t: ValType, natural: u32) !void {
        try f.memArg(natural);
        try f.pop(t);
        try f.pop(.i32);
    }

    fn unary(f: *Function, in: ValType, out: ValType) Error!void {
        try f.pop(in);
        try f.push(out);
    }

    fn binary2(f: *Function, in: ValType, out: ValType) Error!void {
        try f.pop(in);
        try f.pop(in);
        try f.push(out);
    }

    fn call(f: *Function, t: FuncType) Error!void {
        try f.popAll(t.params);
        try f.pushAll(t.results);
    }

    fn three(f: *Function) Error!void {
        for (0..3) |_| try f.pop(.i32);
    }

    fn blockType(f: *Function) !FuncType {
        return switch (try f.r.readBlockType()) {
            .empty => .{ .params = &.{}, .results = &.{} },
            .val_type => |t| .{ .params = &.{}, .results = one(t) },
            .type_idx => |i| if (i < f.m.types.len) f.m.types[i] else error.UnknownType,
        };
    }

    fn instruction(f: *Function) !void {
        try f.spend(1);
        const byte = try f.r.readByte();
        const op: opcodes.Opcode = @enumFromInt(byte);
        switch (op) {
            .@"unreachable" => f.dead(),
            .nop => {},
            .block, .loop, .@"if" => {
                const t = try f.blockType();
                if (op == .@"if") try f.pop(.i32);
                try f.popAll(t.params);
                try f.enter(switch (op) {
                    .block => .block,
                    .loop => .loop,
                    else => .@"if",
                }, t.params, t.results);
                if (op == .@"if") {
                    f.top().skip = @intCast(f.jumps.items.len);
                    try f.jumps.append(f.allocator, .{
                        .pc = 0,
                        .cursor = 0,
                        .arity = @intCast(t.params.len),
                        .height = f.top().height,
                    });
                }
            },
            .@"else" => {
                if (f.top().kind != .@"if") return error.InvalidCode;
                try f.close();
                try f.jump(f.top());
                const c = f.top();
                f.land(c.skip);
                c.skip = no_patch;
                c.kind = .@"else";
                c.dead = false;
                try f.pushAll(c.params);
            },
            .end => {
                try f.close();
                const c = f.ctrls.pop().?;
                if (c.kind == .@"if") {
                    // Without an `else`, the parameters are the results.
                    if (!std.mem.eql(ValType, c.params, c.results)) return error.TypeMismatch;
                    f.land(c.skip);
                }
                var at = c.patches;
                while (at != no_patch) {
                    const next = f.jumps.items[at].pc;
                    f.land(at);
                    at = next;
                }
                if (c.kind != .function) try f.pushAll(c.results);
            },
            .br => {
                const to = try f.label(try f.r.readU32());
                try f.popAll(to.label());
                try f.jump(to);
                f.dead();
            },
            .br_if => {
                const to = try f.label(try f.r.readU32());
                try f.pop(.i32);
                try f.popAll(to.label());
                try f.pushAll(to.label());
                try f.jump(to);
            },
            .br_table => {
                const count = try f.r.readVec(binary.MAX_BR_TABLE);
                try f.pop(.i32);
                const c = f.top();
                const have = f.vals.items[c.height..];
                var arity: ?usize = null;
                for (0..count + 1) |_| {
                    const to = try f.label(try f.r.readU32());
                    const want = to.label();
                    if (arity) |a| if (a != want.len) return error.TypeMismatch;
                    arity = want.len;
                    if (want.len > have.len and !c.dead) return error.TypeMismatch;
                    try f.spend(want.len + 1);
                    for (0..@min(want.len, have.len)) |i| {
                        const got = have[have.len - 1 - i] orelse continue;
                        if (got != want[want.len - 1 - i]) return error.TypeMismatch;
                    }
                    try f.jump(to);
                }
                f.dead();
            },
            .@"return" => {
                try f.popAll(f.ctrls.items[0].results);
                f.dead();
            },
            .call => {
                const i = try f.r.readU32();
                if (i >= f.m.funcs.len) return error.UnknownFunction;
                try f.call(f.m.types[f.m.funcs[i]]);
            },
            .call_indirect => {
                const t = try f.r.readU32();
                if (try f.table(try f.r.readU32()) != .funcref) return error.TypeMismatch;
                if (t >= f.m.types.len) return error.UnknownType;
                try f.pop(.i32);
                try f.call(f.m.types[t]);
            },

            .ref_null => try f.push(try f.r.readRefType()),
            .ref_is_null => {
                if (try f.popAny()) |t| if (!t.isRef()) return error.TypeMismatch;
                try f.push(.i32);
            },
            .ref_func => {
                const i = try f.r.readU32();
                if (i >= f.m.funcs.len) return error.UnknownFunction;
                if (!f.declared.isSet(i)) return error.UndeclaredReference;
                try f.push(.funcref);
            },

            .drop => _ = try f.popAny(),
            .select => {
                try f.pop(.i32);
                const b = try f.popAny();
                const a = try f.popAny();
                for ([_]?ValType{ a, b }) |x| if (x) |t| if (t.isRef()) return error.TypeMismatch;
                if (a != null and b != null and a.? != b.?) return error.TypeMismatch;
                try f.push(a orelse b);
            },
            .select_t => {
                if (try f.r.readVec(1) != 1) return error.InvalidCode;
                const t = try f.r.readValType();
                try f.pop(.i32);
                try f.pop(t);
                try f.unary(t, t);
            },

            .local_get => try f.push(try f.local(try f.r.readU32())),
            .local_set => try f.pop(try f.local(try f.r.readU32())),
            .local_tee => {
                const t = try f.local(try f.r.readU32());
                try f.unary(t, t);
            },
            .global_get, .global_set => {
                const i = try f.r.readU32();
                if (i >= f.m.globals_all.len) return error.UnknownGlobal;
                const g = f.m.globals_all[i];
                if (op == .global_get) return f.push(g.val_type);
                if (!g.mutable) return error.ImmutableGlobal;
                try f.pop(g.val_type);
            },
            .table_get => {
                const t = try f.table(try f.r.readU32());
                try f.unary(.i32, t);
            },
            .table_set => {
                try f.pop(try f.table(try f.r.readU32()));
                try f.pop(.i32);
            },

            .i32_load => try f.load(.i32, 2),
            .i64_load => try f.load(.i64, 3),
            .f32_load => try f.load(.f32, 2),
            .f64_load => try f.load(.f64, 3),
            .i32_load8_s, .i32_load8_u => try f.load(.i32, 0),
            .i32_load16_s, .i32_load16_u => try f.load(.i32, 1),
            .i64_load8_s, .i64_load8_u => try f.load(.i64, 0),
            .i64_load16_s, .i64_load16_u => try f.load(.i64, 1),
            .i64_load32_s, .i64_load32_u => try f.load(.i64, 2),
            .i32_store => try f.store(.i32, 2),
            .i64_store => try f.store(.i64, 3),
            .f32_store => try f.store(.f32, 2),
            .f64_store => try f.store(.f64, 3),
            .i32_store8 => try f.store(.i32, 0),
            .i32_store16 => try f.store(.i32, 1),
            .i64_store8 => try f.store(.i64, 0),
            .i64_store16 => try f.store(.i64, 1),
            .i64_store32 => try f.store(.i64, 2),
            .memory_size => {
                try f.memoryIndex();
                try f.push(.i32);
            },
            .memory_grow => {
                try f.memoryIndex();
                try f.unary(.i32, .i32);
            },

            .i32_const => {
                _ = try f.r.readI32();
                try f.push(.i32);
            },
            .i64_const => {
                _ = try f.r.readI64();
                try f.push(.i64);
            },
            .f32_const => {
                _ = try f.r.readBytes(4);
                try f.push(.f32);
            },
            .f64_const => {
                _ = try f.r.readBytes(8);
                try f.push(.f64);
            },

            .prefix_fc => try f.extended(),

            else => switch (byte) {
                0x45 => try f.unary(.i32, .i32), // eqz
                0x46...0x4F => try f.binary2(.i32, .i32),
                0x50 => try f.unary(.i64, .i32), // eqz
                0x51...0x5A => try f.binary2(.i64, .i32),
                0x5B...0x60 => try f.binary2(.f32, .i32),
                0x61...0x66 => try f.binary2(.f64, .i32),
                0x67...0x69 => try f.unary(.i32, .i32),
                0x6A...0x78 => try f.binary2(.i32, .i32),
                0x79...0x7B => try f.unary(.i64, .i64),
                0x7C...0x8A => try f.binary2(.i64, .i64),
                0x8B...0x91 => try f.unary(.f32, .f32),
                0x92...0x98 => try f.binary2(.f32, .f32),
                0x99...0x9F => try f.unary(.f64, .f64),
                0xA0...0xA6 => try f.binary2(.f64, .f64),
                0xA7 => try f.unary(.i64, .i32), // wrap
                0xA8, 0xA9 => try f.unary(.f32, .i32),
                0xAA, 0xAB => try f.unary(.f64, .i32),
                0xAC, 0xAD => try f.unary(.i32, .i64),
                0xAE, 0xAF => try f.unary(.f32, .i64),
                0xB0, 0xB1 => try f.unary(.f64, .i64),
                0xB2, 0xB3 => try f.unary(.i32, .f32),
                0xB4, 0xB5 => try f.unary(.i64, .f32),
                0xB6 => try f.unary(.f64, .f32),
                0xB7, 0xB8 => try f.unary(.i32, .f64),
                0xB9, 0xBA => try f.unary(.i64, .f64),
                0xBB => try f.unary(.f32, .f64),
                0xBC => try f.unary(.f32, .i32),
                0xBD => try f.unary(.f64, .i64),
                0xBE => try f.unary(.i32, .f32),
                0xBF => try f.unary(.i64, .f64),
                0xC0, 0xC1 => try f.unary(.i32, .i32),
                0xC2...0xC4 => try f.unary(.i64, .i64),
                else => return error.InvalidCode,
            },
        }
    }

    fn data(f: *Function) !void {
        const i = try f.r.readU32();
        // The count section comes before the code, so that one pass can check this.
        const count = f.m.data_count orelse return error.DataCountRequired;
        if (i >= count) return error.UnknownData;
    }

    fn element(f: *Function) !ValType {
        const i = try f.r.readU32();
        if (i >= f.m.elements.len) return error.UnknownElement;
        return f.m.elements[i].type;
    }

    fn extended(f: *Function) !void {
        const op: opcodes.ExtOpcode = @enumFromInt(try f.r.readU32());
        switch (op) {
            .i32_trunc_sat_f32_s, .i32_trunc_sat_f32_u => try f.unary(.f32, .i32),
            .i32_trunc_sat_f64_s, .i32_trunc_sat_f64_u => try f.unary(.f64, .i32),
            .i64_trunc_sat_f32_s, .i64_trunc_sat_f32_u => try f.unary(.f32, .i64),
            .i64_trunc_sat_f64_s, .i64_trunc_sat_f64_u => try f.unary(.f64, .i64),
            .memory_init => {
                try f.data();
                try f.memoryIndex();
                try f.three();
            },
            .data_drop => try f.data(),
            .memory_copy => {
                try f.memoryIndex();
                try f.memoryIndex();
                try f.three();
            },
            .memory_fill => {
                try f.memoryIndex();
                try f.three();
            },
            .table_init => {
                const from = try f.element();
                if (try f.table(try f.r.readU32()) != from) return error.TypeMismatch;
                try f.three();
            },
            .elem_drop => _ = try f.element(),
            .table_copy => {
                const to = try f.table(try f.r.readU32());
                if (try f.table(try f.r.readU32()) != to) return error.TypeMismatch;
                try f.three();
            },
            .table_grow => {
                const t = try f.table(try f.r.readU32());
                try f.pop(.i32);
                try f.unary(t, .i32);
            },
            .table_size => {
                _ = try f.table(try f.r.readU32());
                try f.push(.i32);
            },
            .table_fill => {
                const t = try f.table(try f.r.readU32());
                try f.pop(.i32);
                try f.pop(t);
                try f.pop(.i32);
            },
            _ => return error.InvalidCode,
        }
    }
};
