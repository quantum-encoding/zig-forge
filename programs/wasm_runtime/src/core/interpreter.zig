//! ═══════════════════════════════════════════════════════════════════════════
//! WASM INTERPRETER - Stack-Based Bytecode Execution Engine
//! ═══════════════════════════════════════════════════════════════════════════
//!
//! Executes WebAssembly instructions according to the spec:
//! https://webassembly.github.io/spec/core/exec/index.html
//!
//! It runs validated modules only (see validate.zig), so values carry no types
//! and branches follow the validator's jump table. The guest's calls use frames
//! on the heap, never the host's stack.

const std = @import("std");
const types = @import("types.zig");
const binary = @import("binary.zig");
const opcodes = @import("opcodes.zig");
const validate = @import("validate.zig");

const ValType = types.ValType;
const Value = types.Value;
const FuncType = types.FuncType;
const Module = binary.Module;
const Opcode = opcodes.Opcode;

/// Execution error types
pub const TrapError = error{
    Unreachable,
    IntegerOverflow,
    IntegerDivideByZero,
    InvalidConversionToInteger,
    OutOfBoundsMemoryAccess,
    IndirectCallTypeMismatch,
    UninitializedElement,
    OutOfBoundsTableAccess,
    /// The guest's values need more than `Limits.stack_slots`.
    StackOverflow,
    /// More calls inside one another than `Limits.call_depth`.
    CallStackExhaustion,
    /// The guest used up `Limits.fuel`.
    OutOfFuel,
    /// The guest asked to end (WASI `proc_exit`); nothing of it may run after.
    Exit,
    /// No such export, or it is not a function.
    InvalidFunction,
    /// Arguments that do not fit the function's type.
    ArgumentMismatch,
    /// An imported function that the host does not supply.
    UnknownImport,
    /// A host function gave something else than the import's type says.
    HostResultMismatch,
    /// The module's start function trapped; the instance is not to be used.
    StartFailed,
    /// Bytes that no validated module has.
    InvalidCode,
    OutOfMemory,
};

pub const InitError = TrapError || error{
    /// The module declares more memory than `Limits.memory_pages`.
    MemoryLimit,
    /// The module declares more table entries than `Limits.table_entries`.
    TableLimit,
};

/// What a guest may use up.
pub const Limits = struct {
    /// Pages of 64 KiB; the default is 256 MiB.
    memory_pages: u32 = 4096,
    /// Entries of all tables together, 8 bytes each.
    table_entries: u32 = 1_000_000,
    /// Parameters, locals and operands of all active calls, 8 bytes each.
    stack_slots: u32 = 1 << 20,
    call_depth: u32 = 10_000,
    /// One for each instruction, and one for each 64 bytes that an instruction
    /// moves or clears. null: a guest that loops never comes back.
    fuel: ?u64 = null,
};

pub const Options = struct {
    limits: Limits = .{},
    /// Values of the imported globals, in the order of the imports.
    globals: []const Value = &.{},
};

/// Runtime memory instance
pub const Memory = struct {
    data: []u8,
    /// `max` is what the guest may grow to: the module's maximum or the host's.
    limits: types.Limits,
    allocator: std.mem.Allocator,

    pub const PAGE_SIZE: usize = 65536;
    /// Spec cap: 2^16 pages == 4 GiB.
    pub const MAX_PAGES: u32 = 65536;

    pub fn init(allocator: std.mem.Allocator, limits: types.Limits) !Memory {
        if (limits.min > MAX_PAGES) return error.MemoryLimit;
        const data = try allocator.alloc(u8, @as(usize, limits.min) * PAGE_SIZE);
        @memset(data, 0);
        return .{ .data = data, .limits = limits, .allocator = allocator };
    }

    pub fn deinit(self: *Memory) void {
        self.allocator.free(self.data);
    }

    /// The former size in pages, or -1 when it cannot be had.
    pub fn grow(self: *Memory, pages: u32) i32 {
        const old_pages = self.size();
        const new_pages = @as(u64, old_pages) + pages;
        if (new_pages > @min(self.limits.max orelse MAX_PAGES, MAX_PAGES)) return -1;

        const old = self.data.len;
        const new_size = std.math.cast(usize, new_pages * PAGE_SIZE) orelse return -1;
        self.data = self.allocator.realloc(self.data, new_size) catch return -1;
        @memset(self.data[old..], 0);
        return @intCast(old_pages);
    }

    pub fn size(self: *const Memory) u32 {
        return @intCast(self.data.len / PAGE_SIZE);
    }

    /// The guest's `len` bytes at `addr`. Both are wide: the sum of two u32 the
    /// guest chose must not come round into the memory again.
    pub fn slice(self: *const Memory, addr: u64, len: u64) TrapError![]u8 {
        const end = std.math.add(u64, addr, len) catch return error.OutOfBoundsMemoryAccess;
        if (end > self.data.len) return error.OutOfBoundsMemoryAccess;
        return self.data[@intCast(addr)..][0..@intCast(len)];
    }

    pub fn load(self: *const Memory, comptime T: type, addr: u64) TrapError!T {
        const bytes = try self.slice(addr, @sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
    }

    pub fn store(self: *const Memory, comptime T: type, addr: u64, val: T) TrapError!void {
        const bytes = try self.slice(addr, @sizeOf(T));
        std.mem.writeInt(T, bytes[0..@sizeOf(T)], val, .little);
    }
};

/// Global variable instance
pub const Global = struct {
    value: Value,
    mutable: bool,
};

/// Table instance. Entries are slots (`Value.toSlot`), 0 is null.
pub const Table = struct {
    data: []u64,
    elem_type: ValType,
    max: ?u32,

    fn range(self: *const Table, at: u32, len: u32) TrapError![]u64 {
        if (@as(u64, at) + len > self.data.len) return error.OutOfBoundsTableAccess;
        return self.data[at..][0..len];
    }

    pub fn get(self: *const Table, idx: u32) TrapError!Value {
        return .fromSlot(self.elem_type, (try self.range(idx, 1))[0]);
    }
};

/// Import resolver function type
/// Called when an imported function is invoked
/// Parameters: module name, function name, arguments
/// Returns: result value (or null for void functions)
pub const ImportResolver = *const fn (
    ctx: *anyopaque,
    module: []const u8,
    name: []const u8,
    args: []const Value,
) TrapError!?Value;

const Frame = struct {
    /// Index into the module's own functions.
    func: u32,
    pc: u32,
    /// Cursor into the function's jumps.
    cursor: u32,
    /// First parameter's slot.
    base: u32,
};

/// WASM interpreter instance
pub const Instance = struct {
    allocator: std.mem.Allocator,
    module: *const Module,
    limits: Limits,

    /// An imported memory or table is the instance's own, made as the import
    /// declares it; the host reaches it here.
    memories: []Memory = &.{},
    globals: []Global = &.{},
    tables: []Table = &.{},
    dropped_elements: []bool = &.{},
    dropped_datas: []bool = &.{},

    /// Import resolver for handling imported functions
    import_resolver: ?ImportResolver = null,
    import_resolver_ctx: ?*anyopaque = null,

    /// What is left of `Limits.fuel`; the host may set it anew before a call.
    fuel: u64,

    stack: []u64 = &.{},
    sp: usize = 0,
    frames: std.ArrayList(Frame) = .empty,
    state: enum { new, starting, ready, failed } = .new,

    pub fn init(allocator: std.mem.Allocator, module: *const Module) InitError!Instance {
        return initOptions(allocator, module, .{});
    }

    /// The module's start function runs before the first call, or by `start`:
    /// here the host has not set its import resolver.
    pub fn initOptions(allocator: std.mem.Allocator, module: *const Module, options: Options) InitError!Instance {
        var self = Instance{
            .allocator = allocator,
            .module = module,
            .limits = options.limits,
            .fuel = options.limits.fuel orelse std.math.maxInt(u64),
        };
        errdefer self.deinit();

        // The limits come first: nothing is allocated for a module that breaks them.
        for (module.mems) |m| if (m.limits.min > options.limits.memory_pages) return error.MemoryLimit;
        var entries: u64 = 0;
        for (module.tables_all) |t| entries += t.limits.min;
        if (entries > options.limits.table_entries) return error.TableLimit;

        if (options.globals.len != module.import_global_count) return error.UnknownImport;
        self.globals = try allocator.alloc(Global, module.globals_all.len);
        for (self.globals, module.globals_all, 0..) |*g, t, i| {
            if (i < options.globals.len) {
                g.value = options.globals[i];
                try self.fits(g.value, t.val_type);
            } else {
                g.value = .fromSlot(t.val_type, try self.constant(module.globals[i - options.globals.len].init));
            }
            g.mutable = t.mutable;
        }

        self.memories = try allocator.alloc(Memory, module.mems.len);
        for (self.memories) |*m| m.* = .{ .data = &.{}, .limits = .{ .min = 0 }, .allocator = allocator };
        for (self.memories, module.mems) |*m, t| {
            m.* = try Memory.init(allocator, .{
                .min = t.limits.min,
                .max = @min(t.limits.max orelse Memory.MAX_PAGES, options.limits.memory_pages),
            });
        }

        self.tables = try allocator.alloc(Table, module.tables_all.len);
        for (self.tables, module.tables_all) |*x, t| x.* = .{ .data = &.{}, .elem_type = t.elem_type, .max = t.limits.max };
        for (self.tables, module.tables_all) |*x, t| {
            x.data = try allocator.alloc(u64, t.limits.min);
            @memset(x.data, 0);
        }

        self.dropped_elements = try allocator.alloc(bool, module.elements.len);
        @memset(self.dropped_elements, false);
        self.dropped_datas = try allocator.alloc(bool, module.datas.len);
        @memset(self.dropped_datas, false);

        for (module.elements, 0..) |e, i| {
            switch (e.mode) {
                .active => |a| try self.tableInit(a.table_idx, @intCast(i), @truncate(try self.constant(a.offset.instrs)), 0, @intCast(e.init.len())),
                .passive => continue,
                .declarative => {},
            }
            self.dropped_elements[i] = true;
        }
        for (module.datas, 0..) |d, i| switch (d.mode) {
            .active => |a| {
                const to: u32 = @truncate(try self.constant(a.offset.instrs));
                @memcpy(try self.memories[a.mem_idx].slice(to, d.init.len), d.init);
                self.dropped_datas[i] = true;
            },
            .passive => {},
        };
        return self;
    }

    pub fn deinit(self: *Instance) void {
        self.allocator.free(self.stack);
        self.frames.deinit(self.allocator);
        for (self.memories) |*m| m.deinit();
        self.allocator.free(self.memories);
        for (self.tables) |t| self.allocator.free(t.data);
        self.allocator.free(self.tables);
        self.allocator.free(self.globals);
        self.allocator.free(self.dropped_elements);
        self.allocator.free(self.dropped_datas);
    }

    /// Value of a validated constant expression.
    fn constant(self: *const Instance, code: []const u8) TrapError!u64 {
        var r = binary.Reader.init(code);
        const op: Opcode = @enumFromInt(r.readByte() catch return error.InvalidCode);
        const v: Value = switch (op) {
            .i32_const => .{ .i32 = r.readI32() catch return error.InvalidCode },
            .i64_const => .{ .i64 = r.readI64() catch return error.InvalidCode },
            .f32_const => .{ .f32 = r.readF32() catch return error.InvalidCode },
            .f64_const => .{ .f64 = r.readF64() catch return error.InvalidCode },
            .global_get => self.globals[r.readU32() catch return error.InvalidCode].value,
            .ref_null => .{ .funcref = null },
            .ref_func => .{ .funcref = r.readU32() catch return error.InvalidCode },
            else => return error.InvalidCode,
        };
        return v.toSlot();
    }

    /// A value from the host as this type, a function reference to a function
    /// that is there.
    fn fits(self: *const Instance, v: Value, t: ValType) TrapError!void {
        if (std.meta.activeTag(v) != t) return error.ArgumentMismatch;
        if (t == .funcref) if (v.funcref) |f| if (f >= self.module.funcs.len) return error.ArgumentMismatch;
    }

    /// Runs the module's start function, once.
    pub fn start(self: *Instance) TrapError!void {
        switch (self.state) {
            .ready, .starting => return,
            .failed => return error.StartFailed,
            .new => {},
        }
        const f = self.module.start orelse {
            self.state = .ready;
            return;
        };
        self.state = .starting;
        errdefer self.state = .failed;
        try self.enter(f, &.{}, &.{});
        self.state = .ready;
    }

    /// Call an exported function by name; null when it has no result.
    pub fn call(self: *Instance, name: []const u8, args: []const Value) TrapError!?Value {
        const exp = self.module.findExport(name) orelse return error.InvalidFunction;
        if (exp.desc.kind != .func) return error.InvalidFunction;
        return self.callFunc(exp.desc.idx, args);
    }

    /// Call a function of at most one result by index.
    pub fn callFunc(self: *Instance, func_idx: u32, args: []const Value) TrapError!?Value {
        const t = self.module.getFuncType(func_idx) orelse return error.InvalidFunction;
        if (t.results.len > 1) return error.ArgumentMismatch;
        var result: [1]Value = undefined;
        try self.callResults(func_idx, args, result[0..t.results.len]);
        return if (t.results.len == 0) null else result[0];
    }

    /// Call a function by index, with room for exactly its results.
    pub fn callResults(self: *Instance, func_idx: u32, args: []const Value, results: []Value) TrapError!void {
        const t = self.module.getFuncType(func_idx) orelse return error.InvalidFunction;
        if (args.len != t.params.len or results.len != t.results.len) return error.ArgumentMismatch;
        for (args, t.params) |a, p| try self.fits(a, p);
        try self.start();
        try self.enter(func_idx, args, results);
    }

    fn enter(self: *Instance, func_idx: u32, args: []const Value, results: []Value) TrapError!void {
        // A trap leaves the guest's stack anywhere; a host function may have
        // called us with the caller's frames still on it.
        const sp = self.sp;
        const depth = self.frames.items.len;
        defer {
            self.sp = sp;
            self.frames.shrinkRetainingCapacity(depth);
        }
        try self.room(sp + args.len);
        for (args, self.stack[sp..][0..args.len]) |a, *s| s.* = a.toSlot();
        self.sp = sp + args.len;
        try self.invoke(func_idx);
        if (self.frames.items.len > depth) try self.run(depth);
        const t = self.module.getFuncType(func_idx).?;
        for (results, t.results, self.stack[sp..][0..results.len]) |*r, vt, s| r.* = .fromSlot(vt, s);
    }

    /// Makes the stack at least `need` slots long.
    fn room(self: *Instance, need: usize) TrapError!void {
        if (need <= self.stack.len) return;
        if (need > self.limits.stack_slots) return error.StackOverflow;
        const len = @min(self.limits.stack_slots, @max(need, 2 * self.stack.len, 1024));
        self.stack = try self.allocator.realloc(self.stack, len);
    }

    /// Takes the cost of `bytes` moved or cleared by one instruction. For host
    /// functions too, which work as long as the guest tells them to.
    pub fn charge(self: *Instance, bytes: u64) TrapError!void {
        const cost = bytes / 64;
        if (cost > self.fuel) {
            self.fuel = 0;
            return error.OutOfFuel;
        }
        self.fuel -= cost;
    }

    /// Calls a function whose arguments are on the stack: a host function to its
    /// end, one of the module up to its first instruction.
    fn invoke(self: *Instance, func_idx: u32) TrapError!void {
        const m = self.module;
        const t = m.types[m.funcs[func_idx]];
        const base = self.sp - t.params.len;
        if (func_idx < m.import_func_count) return self.host(func_idx, t, base);

        if (self.frames.items.len >= self.limits.call_depth) return error.CallStackExhaustion;
        const index = func_idx - m.import_func_count;
        const code = &m.codes[index];
        try self.room(self.sp + code.local_count + code.max_height + 1);
        try self.charge(@as(u64, code.local_count) * 8);
        @memset(self.stack[self.sp..][0..code.local_count], 0);
        self.sp += code.local_count;
        try self.frames.append(self.allocator, .{ .func = index, .pc = 0, .cursor = 0, .base = @intCast(base) });
    }

    fn host(self: *Instance, func_idx: u32, t: FuncType, base: usize) TrapError!void {
        const resolver = self.import_resolver orelse return error.UnknownImport;
        const import = self.module.getImport(func_idx).?;
        var few: [16]Value = undefined;
        const args = if (t.params.len <= few.len) few[0..t.params.len] else try self.allocator.alloc(Value, t.params.len);
        defer if (t.params.len > few.len) self.allocator.free(args);
        for (args, t.params, self.stack[base..self.sp]) |*a, vt, s| a.* = .fromSlot(vt, s);

        const result = try resolver(self.import_resolver_ctx.?, import.module, import.name, args);
        self.sp = base;
        if (t.results.len != @intFromBool(result != null)) return error.HostResultMismatch;
        if (result) |v| {
            self.fits(v, t.results[0]) catch return error.HostResultMismatch;
            try self.room(base + 1);
            self.stack[base] = v.toSlot();
            self.sp = base + 1;
        }
    }

    fn tableInit(self: *Instance, table: u32, element: u32, to: u32, from: u32, len: u32) TrapError!void {
        const have: u64 = if (self.dropped_elements[element]) 0 else self.module.elements[element].init.len();
        if (@as(u64, from) + len > have) return error.OutOfBoundsTableAccess;
        const out = try self.tables[table].range(to, len);
        if (len == 0) return;
        switch (self.module.elements[element].init) {
            .funcs => |list| for (out, list[from..][0..len]) |*o, f| {
                o.* = (Value{ .funcref = f }).toSlot();
            },
            .exprs => |list| for (out, list[from..][0..len]) |*o, x| {
                o.* = try self.constant(x.instrs);
            },
        }
    }

    fn tableGrow(self: *Instance, table: u32, fill: u64, count: u32) TrapError!i32 {
        const t = &self.tables[table];
        var total: u64 = count;
        for (self.tables) |x| total += x.data.len;
        const old = t.data.len;
        const new = @as(u64, old) + count;
        if (total > self.limits.table_entries or new > t.max orelse std.math.maxInt(u32)) return -1;
        try self.charge(new * 8);
        t.data = self.allocator.realloc(t.data, @intCast(new)) catch return -1;
        @memset(t.data[old..], fill);
        return @bitCast(@as(u32, @intCast(old)));
    }

    /// Runs until the frames are down to `depth`.
    fn run(self: *Instance, depth: usize) TrapError!void {
        while (self.frames.items.len > depth) {
            const frame = &self.frames.items[self.frames.items.len - 1];
            const code = &self.module.codes[frame.func];
            const t = self.module.types[self.module.func_types[frame.func]];
            var e: Exec = .{
                .i = self,
                .st = self.stack,
                .sp = self.sp,
                .r = .{ .data = code.body, .pos = frame.pc },
                .jumps = code.jumps,
                .cursor = frame.cursor,
                .base = frame.base,
                .operands = frame.base + t.params.len + code.local_count,
            };
            const callee = e.run() catch |err| return switch (err) {
                error.UnexpectedEof, error.InvalidLeb128, error.InvalidBlockType => error.InvalidCode,
                else => |x| x,
            };
            self.sp = e.sp;
            if (callee) |f| {
                frame.pc = @intCast(e.r.pos);
                frame.cursor = e.cursor;
                try self.invoke(f);
            } else {
                const n = t.results.len;
                std.mem.copyForwards(u64, self.stack[frame.base..][0..n], self.stack[e.sp - n ..][0..n]);
                self.sp = frame.base + n;
                _ = self.frames.pop();
            }
        }
    }
};

/// One activation, between two calls. `st` stays where it is as long as no call
/// is made.
const Exec = struct {
    i: *Instance,
    st: []u64,
    sp: usize,
    r: binary.Reader,
    jumps: []const validate.Jump,
    cursor: u32,
    base: usize,
    /// Where this frame's operands begin.
    operands: usize,

    fn push(e: *Exec, slot: u64) void {
        e.st[e.sp] = slot;
        e.sp += 1;
    }

    fn pop(e: *Exec) u64 {
        e.sp -= 1;
        return e.st[e.sp];
    }

    /// `T` is i32, u32, i64, u64, f32 or f64.
    fn popAs(e: *Exec, comptime T: type) T {
        const slot = e.pop();
        return if (@bitSizeOf(T) == 32) @bitCast(@as(u32, @truncate(slot))) else @bitCast(slot);
    }

    fn pushAs(e: *Exec, v: anytype) void {
        e.push(if (@bitSizeOf(@TypeOf(v)) == 32) @as(u32, @bitCast(v)) else @bitCast(v));
    }

    fn jump(e: *Exec, at: u32) void {
        const j = e.jumps[at];
        const to = e.operands + j.height;
        std.mem.copyForwards(u64, e.st[to..][0..j.arity], e.st[e.sp - j.arity ..][0..j.arity]);
        e.sp = to + j.arity;
        e.r.pos = j.pc;
        e.cursor = j.cursor;
    }

    fn memory(e: *Exec) *Memory {
        return &e.i.memories[0];
    }

    fn address(e: *Exec, offset: u32) u64 {
        return @as(u64, e.popAs(u32)) + offset;
    }

    /// `S` is what lies in memory, `T` what it becomes.
    fn load(e: *Exec, comptime S: type, comptime T: type) !void {
        _ = try e.r.readU32();
        const addr = e.address(try e.r.readU32());
        e.pushAs(@as(T, try e.memory().load(S, addr)));
    }

    fn store(e: *Exec, comptime S: type) !void {
        _ = try e.r.readU32();
        const offset = try e.r.readU32();
        const v: S = @truncate(e.pop());
        try e.memory().store(S, e.address(offset), v);
    }

    fn compare(e: *Exec, comptime T: type, comptime op: std.math.CompareOperator) void {
        const b = e.popAs(T);
        const a = e.popAs(T);
        e.push(@intFromBool(switch (op) {
            .lt => a < b,
            .lte => a <= b,
            .eq => a == b,
            .gte => a >= b,
            .gt => a > b,
            .neq => a != b,
        }));
    }

    const Int = enum { add, sub, mul, @"and", @"or", xor, shl, shr, rotl, rotr, div, rem };

    fn int(e: *Exec, comptime T: type, comptime op: Int) TrapError!void {
        const b = e.popAs(T);
        const a = e.popAs(T);
        const U = if (@bitSizeOf(T) == 32) u32 else u64;
        const shift: std.math.Log2Int(T) = @truncate(@as(U, @bitCast(b)));
        e.pushAs(@as(T, switch (op) {
            .add => a +% b,
            .sub => a -% b,
            .mul => a *% b,
            .@"and" => a & b,
            .@"or" => a | b,
            .xor => a ^ b,
            .shl => a << shift,
            .shr => a >> shift,
            .rotl => std.math.rotl(T, a, @as(u32, shift)),
            .rotr => std.math.rotr(T, a, @as(u32, shift)),
            .div => blk: {
                if (b == 0) return error.IntegerDivideByZero;
                if (@typeInfo(T).int.signedness == .signed) {
                    if (b == -1 and a == std.math.minInt(T)) return error.IntegerOverflow;
                }
                break :blk @divTrunc(a, b);
            },
            .rem => blk: {
                if (b == 0) return error.IntegerDivideByZero;
                if (@typeInfo(T).int.signedness == .signed) {
                    // The quotient of the least number overflows, and x86 traps on it.
                    if (b == -1) break :blk 0;
                }
                break :blk @rem(a, b);
            },
        }));
    }

    fn count(e: *Exec, comptime T: type, comptime op: enum { clz, ctz, popcnt }) void {
        const a = e.popAs(T);
        e.pushAs(@as(T, switch (op) {
            .clz => @clz(a),
            .ctz => @ctz(a),
            .popcnt => @popCount(a),
        }));
    }

    fn floatUnary(e: *Exec, comptime F: type, comptime op: enum { abs, neg, ceil, floor, trunc, nearest, sqrt }) void {
        const U = if (F == f32) u32 else u64;
        const sign = @as(U, 1) << (@bitSizeOf(F) - 1);
        // On the bits: these two keep a NaN as it is but for its sign.
        if (op == .abs) return e.pushAs(e.popAs(U) & ~sign);
        if (op == .neg) return e.pushAs(e.popAs(U) ^ sign);
        const a = e.popAs(F);
        // `a + a` makes a signalling NaN quiet, which not every rounding does.
        if (a != a) return e.pushAs(a + a);
        e.pushAs(@as(F, switch (op) {
            .abs, .neg => unreachable,
            .ceil => @ceil(a),
            .floor => @floor(a),
            .trunc => @trunc(a),
            .nearest => nearest(F, a),
            .sqrt => @sqrt(a),
        }));
    }

    fn floatBinary(e: *Exec, comptime F: type, comptime op: enum { add, sub, mul, div, min, max, copysign }) void {
        const U = if (F == f32) u32 else u64;
        const sign = @as(U, 1) << (@bitSizeOf(F) - 1);
        if (op == .copysign) {
            const b = e.popAs(U);
            return e.pushAs((e.popAs(U) & ~sign) | (b & sign));
        }
        const b = e.popAs(F);
        const a = e.popAs(F);
        e.pushAs(@as(F, switch (op) {
            .copysign => unreachable,
            .add => a + b,
            .sub => a - b,
            .mul => a * b,
            .div => a / b,
            .min, .max => blk: {
                if (a != a or b != b) break :blk a + b;
                // Equal, or zeros of two signs: -0 is the lesser.
                if (a == b) {
                    const x: U = @bitCast(a);
                    const y: U = @bitCast(b);
                    break :blk @bitCast(if (op == .min) x | y else x & y);
                }
                break :blk if ((a < b) == (op == .min)) a else b;
            },
        }));
    }

    fn truncate(e: *Exec, comptime F: type, comptime I: type) TrapError!void {
        e.pushAs(try truncFloatToInt(I, F, e.popAs(F)));
    }

    fn saturate(e: *Exec, comptime F: type, comptime I: type) void {
        e.pushAs(truncSatFloatToInt(I, F, e.popAs(F)));
    }

    fn convert(e: *Exec, comptime I: type, comptime F: type) void {
        e.pushAs(@as(F, @floatFromInt(e.popAs(I))));
    }

    fn extend(e: *Exec, comptime S: type, comptime T: type) void {
        e.pushAs(@as(T, @as(S, @truncate(e.popAs(T)))));
    }

    /// A function to call, or null when this one has returned.
    fn run(e: *Exec) !?u32 {
        while (!e.r.isEof()) {
            if (e.i.fuel == 0) return error.OutOfFuel;
            e.i.fuel -= 1;
            const op: Opcode = @enumFromInt(try e.r.readByte());
            switch (op) {
                .@"unreachable" => return error.Unreachable,
                .nop, .end => {},
                .block, .loop => _ = try e.r.readBlockType(),
                .@"if" => {
                    _ = try e.r.readBlockType();
                    if (e.popAs(u32) == 0) e.jump(e.cursor) else e.cursor += 1;
                },
                // Met only at the end of the first arm.
                .@"else" => e.jump(e.cursor),
                .br => e.jump(e.cursor),
                .br_if => {
                    _ = try e.r.readU32();
                    if (e.popAs(u32) != 0) e.jump(e.cursor) else e.cursor += 1;
                },
                .br_table => {
                    const n = try e.r.readU32();
                    e.jump(e.cursor + @min(e.popAs(u32), n));
                },
                .@"return" => return null,
                .call => return try e.r.readU32(),
                .call_indirect => {
                    const want = e.i.module.types[try e.r.readU32()];
                    const table = &e.i.tables[try e.r.readU32()];
                    const f = (try table.get(e.popAs(u32))).funcref orelse return error.UninitializedElement;
                    if (!want.eql(e.i.module.getFuncType(f).?)) return error.IndirectCallTypeMismatch;
                    return f;
                },

                .ref_null => {
                    _ = try e.r.readByte();
                    e.push(0);
                },
                .ref_is_null => e.push(@intFromBool(e.pop() == 0)),
                .ref_func => e.push((Value{ .funcref = try e.r.readU32() }).toSlot()),

                .drop => _ = e.pop(),
                .select, .select_t => {
                    if (op == .select_t) _ = try e.r.readBytes(2);
                    const c = e.popAs(u32);
                    const b = e.pop();
                    if (c == 0) e.st[e.sp - 1] = b;
                },

                .local_get => e.push(e.st[e.base + try e.r.readU32()]),
                .local_set => {
                    const at = e.base + try e.r.readU32();
                    e.st[at] = e.pop();
                },
                .local_tee => e.st[e.base + try e.r.readU32()] = e.st[e.sp - 1],
                .global_get => e.push(e.i.globals[try e.r.readU32()].value.toSlot()),
                .global_set => {
                    const g = &e.i.globals[try e.r.readU32()];
                    g.value = .fromSlot(std.meta.activeTag(g.value), e.pop());
                },
                .table_get => {
                    const t = &e.i.tables[try e.r.readU32()];
                    e.push((try t.range(e.popAs(u32), 1))[0]);
                },
                .table_set => {
                    const t = &e.i.tables[try e.r.readU32()];
                    const v = e.pop();
                    (try t.range(e.popAs(u32), 1))[0] = v;
                },

                .i32_load, .f32_load, .i64_load32_u => try e.load(u32, u64),
                .i64_load, .f64_load => try e.load(u64, u64),
                .i32_load8_s => try e.load(i8, i32),
                .i32_load8_u, .i64_load8_u => try e.load(u8, u64),
                .i32_load16_s => try e.load(i16, i32),
                .i32_load16_u, .i64_load16_u => try e.load(u16, u64),
                .i64_load8_s => try e.load(i8, i64),
                .i64_load16_s => try e.load(i16, i64),
                .i64_load32_s => try e.load(i32, i64),
                .i32_store8, .i64_store8 => try e.store(u8),
                .i32_store16, .i64_store16 => try e.store(u16),
                .i32_store, .f32_store, .i64_store32 => try e.store(u32),
                .i64_store, .f64_store => try e.store(u64),

                .memory_size => {
                    _ = try e.r.readByte();
                    e.push(e.memory().size());
                },
                .memory_grow => {
                    _ = try e.r.readByte();
                    const pages = e.popAs(u32);
                    // The old bytes may have to be moved, whether or not there are new ones.
                    try e.i.charge(e.memory().data.len);
                    const was = e.memory().grow(pages);
                    if (was >= 0) try e.i.charge(@as(u64, pages) * Memory.PAGE_SIZE);
                    e.pushAs(was);
                },

                .i32_const => e.pushAs(try e.r.readI32()),
                .i64_const => e.pushAs(try e.r.readI64()),
                .f32_const => e.push(std.mem.readInt(u32, (try e.r.readBytes(4))[0..4], .little)),
                .f64_const => e.push(std.mem.readInt(u64, (try e.r.readBytes(8))[0..8], .little)),

                .i32_eqz => e.push(@intFromBool(e.popAs(u32) == 0)),
                .i32_eq => e.compare(i32, .eq),
                .i32_ne => e.compare(i32, .neq),
                .i32_lt_s => e.compare(i32, .lt),
                .i32_lt_u => e.compare(u32, .lt),
                .i32_gt_s => e.compare(i32, .gt),
                .i32_gt_u => e.compare(u32, .gt),
                .i32_le_s => e.compare(i32, .lte),
                .i32_le_u => e.compare(u32, .lte),
                .i32_ge_s => e.compare(i32, .gte),
                .i32_ge_u => e.compare(u32, .gte),
                .i64_eqz => e.push(@intFromBool(e.pop() == 0)),
                .i64_eq => e.compare(i64, .eq),
                .i64_ne => e.compare(i64, .neq),
                .i64_lt_s => e.compare(i64, .lt),
                .i64_lt_u => e.compare(u64, .lt),
                .i64_gt_s => e.compare(i64, .gt),
                .i64_gt_u => e.compare(u64, .gt),
                .i64_le_s => e.compare(i64, .lte),
                .i64_le_u => e.compare(u64, .lte),
                .i64_ge_s => e.compare(i64, .gte),
                .i64_ge_u => e.compare(u64, .gte),
                .f32_eq => e.compare(f32, .eq),
                .f32_ne => e.compare(f32, .neq),
                .f32_lt => e.compare(f32, .lt),
                .f32_gt => e.compare(f32, .gt),
                .f32_le => e.compare(f32, .lte),
                .f32_ge => e.compare(f32, .gte),
                .f64_eq => e.compare(f64, .eq),
                .f64_ne => e.compare(f64, .neq),
                .f64_lt => e.compare(f64, .lt),
                .f64_gt => e.compare(f64, .gt),
                .f64_le => e.compare(f64, .lte),
                .f64_ge => e.compare(f64, .gte),

                .i32_clz => e.count(u32, .clz),
                .i32_ctz => e.count(u32, .ctz),
                .i32_popcnt => e.count(u32, .popcnt),
                .i32_add => try e.int(i32, .add),
                .i32_sub => try e.int(i32, .sub),
                .i32_mul => try e.int(i32, .mul),
                .i32_div_s => try e.int(i32, .div),
                .i32_div_u => try e.int(u32, .div),
                .i32_rem_s => try e.int(i32, .rem),
                .i32_rem_u => try e.int(u32, .rem),
                .i32_and => try e.int(u32, .@"and"),
                .i32_or => try e.int(u32, .@"or"),
                .i32_xor => try e.int(u32, .xor),
                .i32_shl => try e.int(u32, .shl),
                .i32_shr_s => try e.int(i32, .shr),
                .i32_shr_u => try e.int(u32, .shr),
                .i32_rotl => try e.int(u32, .rotl),
                .i32_rotr => try e.int(u32, .rotr),
                .i64_clz => e.count(u64, .clz),
                .i64_ctz => e.count(u64, .ctz),
                .i64_popcnt => e.count(u64, .popcnt),
                .i64_add => try e.int(i64, .add),
                .i64_sub => try e.int(i64, .sub),
                .i64_mul => try e.int(i64, .mul),
                .i64_div_s => try e.int(i64, .div),
                .i64_div_u => try e.int(u64, .div),
                .i64_rem_s => try e.int(i64, .rem),
                .i64_rem_u => try e.int(u64, .rem),
                .i64_and => try e.int(u64, .@"and"),
                .i64_or => try e.int(u64, .@"or"),
                .i64_xor => try e.int(u64, .xor),
                .i64_shl => try e.int(u64, .shl),
                .i64_shr_s => try e.int(i64, .shr),
                .i64_shr_u => try e.int(u64, .shr),
                .i64_rotl => try e.int(u64, .rotl),
                .i64_rotr => try e.int(u64, .rotr),

                .f32_abs => e.floatUnary(f32, .abs),
                .f32_neg => e.floatUnary(f32, .neg),
                .f32_ceil => e.floatUnary(f32, .ceil),
                .f32_floor => e.floatUnary(f32, .floor),
                .f32_trunc => e.floatUnary(f32, .trunc),
                .f32_nearest => e.floatUnary(f32, .nearest),
                .f32_sqrt => e.floatUnary(f32, .sqrt),
                .f32_add => e.floatBinary(f32, .add),
                .f32_sub => e.floatBinary(f32, .sub),
                .f32_mul => e.floatBinary(f32, .mul),
                .f32_div => e.floatBinary(f32, .div),
                .f32_min => e.floatBinary(f32, .min),
                .f32_max => e.floatBinary(f32, .max),
                .f32_copysign => e.floatBinary(f32, .copysign),
                .f64_abs => e.floatUnary(f64, .abs),
                .f64_neg => e.floatUnary(f64, .neg),
                .f64_ceil => e.floatUnary(f64, .ceil),
                .f64_floor => e.floatUnary(f64, .floor),
                .f64_trunc => e.floatUnary(f64, .trunc),
                .f64_nearest => e.floatUnary(f64, .nearest),
                .f64_sqrt => e.floatUnary(f64, .sqrt),
                .f64_add => e.floatBinary(f64, .add),
                .f64_sub => e.floatBinary(f64, .sub),
                .f64_mul => e.floatBinary(f64, .mul),
                .f64_div => e.floatBinary(f64, .div),
                .f64_min => e.floatBinary(f64, .min),
                .f64_max => e.floatBinary(f64, .max),
                .f64_copysign => e.floatBinary(f64, .copysign),

                .i32_wrap_i64 => e.push(@as(u32, @truncate(e.pop()))),
                .i32_trunc_f32_s => try e.truncate(f32, i32),
                .i32_trunc_f32_u => try e.truncate(f32, u32),
                .i32_trunc_f64_s => try e.truncate(f64, i32),
                .i32_trunc_f64_u => try e.truncate(f64, u32),
                .i64_extend_i32_s => e.pushAs(@as(i64, e.popAs(i32))),
                .i64_extend_i32_u => e.push(e.popAs(u32)),
                .i64_trunc_f32_s => try e.truncate(f32, i64),
                .i64_trunc_f32_u => try e.truncate(f32, u64),
                .i64_trunc_f64_s => try e.truncate(f64, i64),
                .i64_trunc_f64_u => try e.truncate(f64, u64),
                .f32_convert_i32_s => e.convert(i32, f32),
                .f32_convert_i32_u => e.convert(u32, f32),
                .f32_convert_i64_s => e.convert(i64, f32),
                .f32_convert_i64_u => e.convert(u64, f32),
                .f32_demote_f64 => e.pushAs(@as(f32, @floatCast(e.popAs(f64)))),
                .f64_convert_i32_s => e.convert(i32, f64),
                .f64_convert_i32_u => e.convert(u32, f64),
                .f64_convert_i64_s => e.convert(i64, f64),
                .f64_convert_i64_u => e.convert(u64, f64),
                .f64_promote_f32 => e.pushAs(@as(f64, @floatCast(e.popAs(f32)))),
                .i32_reinterpret_f32, .i64_reinterpret_f64, .f32_reinterpret_i32, .f64_reinterpret_i64 => {},

                .i32_extend8_s => e.extend(i8, i32),
                .i32_extend16_s => e.extend(i16, i32),
                .i64_extend8_s => e.extend(i8, i64),
                .i64_extend16_s => e.extend(i16, i64),
                .i64_extend32_s => e.extend(i32, i64),

                .prefix_fc => try e.extended(),
                .prefix_fd, _ => return error.InvalidCode,
            }
        }
        return null;
    }

    fn extended(e: *Exec) !void {
        const op: opcodes.ExtOpcode = @enumFromInt(try e.r.readU32());
        switch (op) {
            .i32_trunc_sat_f32_s => e.saturate(f32, i32),
            .i32_trunc_sat_f32_u => e.saturate(f32, u32),
            .i32_trunc_sat_f64_s => e.saturate(f64, i32),
            .i32_trunc_sat_f64_u => e.saturate(f64, u32),
            .i64_trunc_sat_f32_s => e.saturate(f32, i64),
            .i64_trunc_sat_f32_u => e.saturate(f32, u64),
            .i64_trunc_sat_f64_s => e.saturate(f64, i64),
            .i64_trunc_sat_f64_u => e.saturate(f64, u64),

            .memory_init => {
                const index = try e.r.readU32();
                _ = try e.r.readByte();
                const len = e.popAs(u32);
                const from = e.popAs(u32);
                const to = e.popAs(u32);
                const have: []const u8 = if (e.i.dropped_datas[index]) &.{} else e.i.module.datas[index].init;
                if (@as(u64, from) + len > have.len) return error.OutOfBoundsMemoryAccess;
                const out = try e.memory().slice(to, len);
                try e.i.charge(len);
                @memcpy(out, have[from..][0..len]);
            },
            .data_drop => e.i.dropped_datas[try e.r.readU32()] = true,
            .memory_copy => {
                _ = try e.r.readBytes(2);
                const len = e.popAs(u32);
                const from = try e.memory().slice(e.popAs(u32), len);
                const to = try e.memory().slice(e.popAs(u32), len);
                try e.i.charge(len);
                move(u8, to, from);
            },
            .memory_fill => {
                _ = try e.r.readByte();
                const len = e.popAs(u32);
                const byte: u8 = @truncate(e.pop());
                const out = try e.memory().slice(e.popAs(u32), len);
                try e.i.charge(len);
                @memset(out, byte);
            },

            .table_init => {
                const element = try e.r.readU32();
                const table = try e.r.readU32();
                const len = e.popAs(u32);
                const from = e.popAs(u32);
                const to = e.popAs(u32);
                try e.i.charge(@as(u64, len) * 8);
                try e.i.tableInit(table, element, to, from, len);
            },
            .elem_drop => e.i.dropped_elements[try e.r.readU32()] = true,
            .table_copy => {
                const into = &e.i.tables[try e.r.readU32()];
                const out_of = &e.i.tables[try e.r.readU32()];
                const len = e.popAs(u32);
                const from = try out_of.range(e.popAs(u32), len);
                const to = try into.range(e.popAs(u32), len);
                try e.i.charge(@as(u64, len) * 8);
                move(u64, to, from);
            },
            .table_grow => {
                const table = try e.r.readU32();
                const n = e.popAs(u32);
                const fill = e.pop();
                e.pushAs(try e.i.tableGrow(table, fill, n));
            },
            .table_size => e.push(e.i.tables[try e.r.readU32()].data.len),
            .table_fill => {
                const t = &e.i.tables[try e.r.readU32()];
                const len = e.popAs(u32);
                const v = e.pop();
                const out = try t.range(e.popAs(u32), len);
                try e.i.charge(@as(u64, len) * 8);
                @memset(out, v);
            },
            _ => return error.InvalidCode,
        }
    }
};

/// The two may overlap.
fn move(comptime T: type, to: []T, from: []const T) void {
    if (@intFromPtr(to.ptr) <= @intFromPtr(from.ptr)) {
        std.mem.copyForwards(T, to, from);
    } else {
        std.mem.copyBackwards(T, to, from);
    }
}

/// To the nearest integer, the even one of two as near.
fn nearest(comptime F: type, a: F) F {
    // From here on every number is an integer already.
    const whole: F = if (F == f32) 1 << 23 else 1 << 52;
    if (@abs(a) >= whole) return a;
    const down = @floor(a);
    const rest = a - down;
    const r = if (rest < 0.5 or (rest == 0.5 and @rem(down, 2) == 0)) down else down + 1;
    return std.math.copysign(r, a);
}

/// Trapping float→int truncation (`iNN.trunc_fMM_s/u`).
///
/// Exec §4.3.3 trunc: NaN traps, and a value whose truncation falls outside the
/// target range traps. Both are checked before `@intFromFloat`, which is illegal
/// behavior on an out-of-range input.
///
/// The bounds are exact powers of two, so that the float type holds them: for a
/// signed N-bit int the truncated range is [-2^(N-1), 2^(N-1)), for unsigned
/// [0, 2^N). `maxInt` would be wrong: maxInt(i32) rounds up to 2^31 in f32.
fn truncFloatToInt(comptime I: type, comptime F: type, a: F) TrapError!I {
    if (std.math.isNan(a)) return error.InvalidConversionToInteger;
    const t = @trunc(a);
    if (!(t >= lowest(I, F) and t < past(I, F))) return error.IntegerOverflow;
    return @intFromFloat(t);
}

/// Saturating float→int truncation (`iNN.trunc_sat_fMM_s/u`): NaN yields 0 and
/// out-of-range values the nearest bound.
fn truncSatFloatToInt(comptime I: type, comptime F: type, a: F) I {
    if (std.math.isNan(a)) return 0;
    const t = @trunc(a);
    if (t < lowest(I, F)) return std.math.minInt(I);
    if (t >= past(I, F)) return std.math.maxInt(I);
    return @intFromFloat(t);
}

fn lowest(comptime I: type, comptime F: type) F {
    return @floatFromInt(std.math.minInt(I));
}

fn past(comptime I: type, comptime F: type) F {
    return @floatFromInt(@as(u128, std.math.maxInt(I)) + 1);
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "memory operations" {
    var mem = try Memory.init(std.testing.allocator, .{ .min = 1 });
    defer mem.deinit();

    try mem.store(i32, 0, 0x12345678);
    try std.testing.expectEqual(@as(i32, 0x12345678), try mem.load(i32, 0));
    try std.testing.expectEqual(@as(u8, 0x78), try mem.load(u8, 0));

    // The last valid i32 is [len-4 .. len).
    const len = mem.data.len;
    _ = try mem.load(i32, len - 4);
    try std.testing.expectError(error.OutOfBoundsMemoryAccess, mem.load(i32, len - 3));
    try std.testing.expectError(error.OutOfBoundsMemoryAccess, mem.store(u8, len, 0));
    try std.testing.expectError(error.OutOfBoundsMemoryAccess, mem.load(u8, std.math.maxInt(u64)));
}

test "memory grow" {
    var mem = try Memory.init(std.testing.allocator, .{ .min = 1, .max = 3 });
    defer mem.deinit();

    try std.testing.expectEqual(@as(i32, 1), mem.grow(1));
    try std.testing.expectEqual(@as(u32, 2), mem.size());
    try std.testing.expectEqual(@as(i32, -1), mem.grow(2));
    try std.testing.expectEqual(@as(i32, -1), mem.grow(0xFFFF_FFFF));
    try std.testing.expectEqual(@as(u32, 2), mem.size());
}
