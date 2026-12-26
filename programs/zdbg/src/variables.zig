//! The variables of a stopped program: where they are, what type they have, and their value
//! as text. The program's memory and its debugging information may be damaged or hostile, so
//! that depth, size and the number of elements are bounded.

const std = @import("std");
const bytes = @import("bytes.zig");
const dwarf = @import("dwarf.zig");
const machine = @import("machine.zig");
const terminal = @import("text.zig");
const expression = @import("expression.zig");
const Cursor = bytes.Cursor;
const variables = @This();
const Dwarf = dwarf.Dwarf;
const Unit = dwarf.Unit;
const Entry = dwarf.Entry;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const TAG = std.dwarf.TAG;
const FORM = std.dwarf.FORM;

pub const Error = dwarf.Error || expression.Error || error{ NoSuchName, NoPlace, NotAStructure, NotAPointer, NoType, NotAnExpression, TooLarge, OptimizedOut, ImplicitPointer };

const hops_max = 16;
const pieces_max = 32;
/// So many callers may be asked for what a register had.
const callers_max = 64;
/// The most that is read for one value that is not in one place in memory.
const object_max = 1 << 16;

/// A function at a point of its execution.
pub const Frame = struct {
    d: *Dwarf,
    /// Added to the addresses in the file.
    slide: u64,
    /// In the file: of the instruction, or for a caller of the byte before its return address.
    pc: u64,
    registers: *const machine.Registers,
    /// The vector registers, known only in the innermost frame.
    vectors: ?*const [32][16]u8 = null,
    memory: machine.Memory,
    cfa: ?u64 = null,
    caller: ?*const Frame = null,
    /// The address in the file to which the caller returns: `caller.pc` + 1.
    return_pc: ?u64 = null,
    host: Host = .{},

    fn context(f: *const Frame, x: *Asked) expression.Context {
        return .{
            .registers = f.registers,
            .memory = f.memory,
            .cfa = f.cfa,
            .slide = f.slide,
            .address_size = x.u.address_size,
            .wide = x.u.wide,
            .version = x.u.version,
            .ctx = x,
            .vtable = &Asked.vtable,
        };
    }
};

/// What only the debugger knows.
pub const Host = struct {
    ctx: ?*anyopaque = null,
    /// Where a variable of the current thread is, by its module and its offset in the
    /// module's block.
    threadLocal: ?*const fn (*anyopaque, slide: u64, offset: u64) ?u64 = null,
    /// The name of the function at an address in memory.
    function: ?*const fn (*anyopaque, addr: u64) ?[]const u8 = null,
};

/// Answers for expressions.
const Asked = struct {
    f: *const Frame,
    u: *const Unit,
    arena: Allocator,
    /// How many callers have been asked on the way here.
    callers: u32 = 0,

    const vtable: expression.Context.VTable = .{ .address = address, .baseType = baseType, .entryValue = entryValue, .threadLocal = threadLocal };

    fn of(ctx: *anyopaque) *Asked {
        return @ptrCast(@alignCast(ctx));
    }

    fn address(ctx: *anyopaque, index: u64) ?u64 {
        return of(ctx).f.d.indexedAddress(of(ctx).u, index);
    }

    fn baseType(ctx: *anyopaque, entry: u64) ?expression.Type {
        const x = of(ctx);
        // Inside an expression the reference counts from the start of the unit; 0 is no type.
        if (entry == 0) return .{};
        const t = typeAt(x.f.d, x.u.start +| entry) catch return null;
        if (t.size == 0 or t.size > 8) return null;
        return .{ .size = @intCast(t.size), .kind = switch (t.kind) {
            .signed, .signed_char => .signed,
            .unsigned, .unsigned_char, .boolean, .utf => .unsigned,
            .float => .float,
            else => return null,
        } };
    }

    fn threadLocal(ctx: *anyopaque, offset: u64) ?u64 {
        const f = of(ctx).f;
        return (f.host.threadLocal orelse return null)(f.host.ctx orelse return null, f.slide, offset);
    }

    fn entryValue(ctx: *anyopaque, code: []const u8) ?u64 {
        const x = of(ctx);
        return callSite(x.f, code, x.arena, x.callers + 1) catch null;
    }
};

/// What a register had when the function was called, by what the caller's compiler noted at
/// the call.
fn callSite(f: *const Frame, code: []const u8, arena: Allocator, callers: u32) Error!u64 {
    if (callers > callers_max) return error.Unavailable;
    const caller = f.caller orelse return error.Unavailable;
    const pc = f.return_pc orelse return error.Unavailable;
    const d = caller.d;
    const u = try d.unitAt(caller.pc) orelse return error.Unavailable;
    var scopes: std.ArrayList(dwarf.Scope) = .empty;
    try d.scopesAt(u, caller.pc, arena, &scopes);
    if (scopes.items.len == 0) return error.Unavailable;
    var w = try d.walk(u, scopes.items[0].entry);
    var e: Entry = .{};
    var depth: usize = 0;
    var here = false;
    while (true) {
        switch (try w.next(&e)) {
            .end => return error.Unavailable,
            .up => {
                if (here) return error.Unavailable;
                depth -|= 1;
                if (depth == 0) return error.Unavailable;
            },
            .entry => {
                // DW_TAG_call_site_parameter and its forerunner.
                if (here and (e.tag == 0x49 or e.tag == 0x410a)) {
                    if (e.get(.location)) |l| if (std.mem.eql(u8, l.b, code)) {
                        const v = e.get(.call_value) orelse return error.Unavailable;
                        var asked: Asked = .{ .f = caller, .u = u, .arena = arena, .callers = callers };
                        var c = caller.context(&asked);
                        c.frame_base = frameBaseOf(caller, u, scopes.items[0].entry, arena, callers) catch null;
                        return expression.value(v.b, &c);
                    };
                }
                if (e.tag == 0x48 or e.tag == 0x4109) {
                    const at = e.get(.call_return_pc) orelse e.get(.low_pc);
                    here = if (at) |v| d.address(u, v) == pc else false;
                    if (here and !e.children) return error.Unavailable;
                    // After a tail call this is another function than the one that was called.
                    if (here) if (e.get(.call_origin) orelse e.get(.abstract_origin)) |o| {
                        if (!try sameFunction(f, d, d.reference(u, o) orelse return error.Unavailable, arena)) return error.Unavailable;
                    };
                }
                if (e.children) depth += 1;
                if (depth == 0) return error.Unavailable;
            },
        }
    }
}

fn sameFunction(f: *const Frame, d: *Dwarf, entry: u64, arena: Allocator) Error!bool {
    // Another module: nothing to compare.
    if (f.d != d) return true;
    const u = try d.unitAt(f.pc) orelse return false;
    var scopes: std.ArrayList(dwarf.Scope) = .empty;
    try d.scopesAt(u, f.pc, arena, &scopes);
    if (scopes.items.len == 0) return false;
    if (scopes.items[0].entry == entry) return true;
    // The call may name the declaration, or the abstract function.
    return std.mem.eql(u8, (try d.nameOf(scopes.items[0].entry)).best(), (try d.nameOf(entry)).best());
}

fn frameBase(f: *const Frame, u: *Unit, function: u64, arena: Allocator) Error!u64 {
    return frameBaseOf(f, u, function, arena, 0);
}

fn frameBaseOf(f: *const Frame, u: *Unit, function: u64, arena: Allocator, callers: u32) Error!u64 {
    var e: Entry = .{};
    _ = try f.d.entryAt(function, &e);
    const code = try locationOf(f.d, u, e.get(.frame_base) orelse return error.Unavailable, f.pc) orelse return error.Unavailable;
    var asked: Asked = .{ .f = f, .u = u, .arena = arena, .callers = callers };
    return expression.value(code, &f.context(&asked));
}

/// The expression of a location attribute that is valid at `pc`, or null.
pub fn locationOf(d: *const Dwarf, u: *const Unit, v: dwarf.Value, pc: u64) Error!?[]const u8 {
    if (v.isBlock()) return v.b;
    if (v.form == FORM.loclistx) {
        const size: u8 = if (u.wide) 8 else 4;
        const slot = std.math.add(u64, u.loclists_base, std.math.mul(u64, v.n, size) catch return error.Malformed) catch return error.Malformed;
        var c = try Cursor.from(d.s.loclists, slot);
        return locationList(d, u, std.math.add(u64, u.loclists_base, try c.offset(u.wide)) catch return error.Malformed, pc);
    }
    switch (v.form) {
        FORM.sec_offset, FORM.data4, FORM.data8 => {},
        else => return error.Unsupported,
    }
    if (u.version >= 5) return locationList(d, u, v.n, pc);
    var c = try Cursor.from(d.s.loc, v.n);
    const highest: u64 = if (u.address_size == 8) std.math.maxInt(u64) else std.math.maxInt(u32);
    var base = u.low_pc;
    while (true) {
        const low = try c.sized(u.address_size);
        const high = try c.sized(u.address_size);
        if (low == 0 and high == 0) return null;
        if (low == highest) {
            base = high;
            continue;
        }
        const code = try c.take(try c.int(u16));
        if (pc >= base +% low and pc < base +% high) return code;
    }
}

fn locationList(d: *const Dwarf, u: *const Unit, offset: u64, pc: u64) Error!?[]const u8 {
    var c = try Cursor.from(d.s.loclists, offset);
    var base = u.low_pc;
    var default: ?[]const u8 = null;
    while (true) {
        var low: u64 = 0;
        var high: u64 = 0;
        const kind = try c.int(u8);
        switch (kind) {
            0 => return default,
            1 => {
                base = d.indexedAddress(u, try c.uleb()) orelse return error.Malformed;
                continue;
            },
            2 => {
                low = d.indexedAddress(u, try c.uleb()) orelse return error.Malformed;
                high = d.indexedAddress(u, try c.uleb()) orelse return error.Malformed;
            },
            3 => {
                low = d.indexedAddress(u, try c.uleb()) orelse return error.Malformed;
                high = low +| try c.uleb();
            },
            4 => {
                low = base +% try c.uleb();
                high = base +% try c.uleb();
            },
            5 => {},
            6 => {
                base = try c.sized(u.address_size);
                continue;
            },
            7 => {
                low = try c.sized(u.address_size);
                high = try c.sized(u.address_size);
            },
            8 => {
                low = try c.sized(u.address_size);
                high = low +| try c.uleb();
            },
            // GCC's view numbers, which divide what happens at one address.
            9 => {
                _ = try c.uleb();
                _ = try c.uleb();
                continue;
            },
            else => return error.Malformed,
        }
        const code = try c.take(try c.uleb());
        if (kind == 5) default = code else if (pc >= low and pc < high) return code;
    }
}

pub const Kind = enum {
    none,
    boolean,
    signed,
    unsigned,
    signed_char,
    unsigned_char,
    utf,
    float,
    pointer,
    reference,
    structure,
    @"union",
    enumeration,
    array,
    function,
    other,
};

/// A type without the names and qualifiers around it.
pub const Type = struct {
    kind: Kind,
    /// Its entry; 0 for void.
    entry: u64,
    /// In bytes; of an array 0 when it is not known.
    size: u64,
    /// What a pointer points to, or an array consists of.
    target: ?u64 = null,
};

pub fn typeAt(d: *Dwarf, entry: u64) Error!Type {
    return typeWithin(d, entry, 0);
}

fn typeWithin(d: *Dwarf, entry: u64, depth: u32) Error!Type {
    var at = entry;
    var e: Entry = .{};
    for (0..hops_max) |_| {
        if (at == 0) return .{ .kind = .none, .entry = 0, .size = 0 };
        const u = try d.entryAt(at, &e);
        const target: ?u64 = if (e.get(.type)) |v| d.reference(u, v) orelse return error.Malformed else null;
        var t: Type = .{ .kind = .other, .entry = at, .size = e.number(.byte_size) orelse 0, .target = target };
        if (t.size == 0) if (e.number(.bit_size)) |n| {
            t.size = (n +| 7) / 8;
        };
        switch (e.tag) {
            TAG.typedef, TAG.const_type, TAG.volatile_type, TAG.restrict_type, TAG.atomic_type, TAG.packed_type, TAG.immutable_type => {
                at = target orelse 0;
                continue;
            },
            TAG.base_type => t.kind = switch (e.number(.encoding) orelse 0) {
                2 => .boolean,
                4 => .float,
                5, 0xd => .signed,
                6 => .signed_char,
                7, 0xe, 1 => .unsigned,
                8 => .unsigned_char,
                0x10, 0x12 => .utf,
                else => .other,
            },
            TAG.unspecified_type => t.kind = .none,
            TAG.pointer_type, TAG.reference_type, TAG.rvalue_reference_type => {
                t.kind = if (e.tag == TAG.pointer_type) .pointer else .reference;
                if (t.size == 0) t.size = u.address_size;
            },
            TAG.structure_type, TAG.class_type, TAG.interface_type, TAG.union_type => {
                t.kind = if (e.tag == TAG.union_type) .@"union" else .structure;
                // Described in a type unit of its own.
                if (e.get(.signature)) |v| {
                    at = d.reference(u, v) orelse return error.Malformed;
                    continue;
                }
            },
            TAG.enumeration_type => {
                t.kind = .enumeration;
                if (e.get(.signature)) |v| {
                    at = d.reference(u, v) orelse return error.Malformed;
                    continue;
                }
                if (t.size == 0 and target != null and depth < 4) t.size = (try typeWithin(d, target.?, depth + 1)).size;
            },
            TAG.array_type => t.kind = .array,
            TAG.subroutine_type, TAG.subprogram => t.kind = .function,
            TAG.ptr_to_member_type => {
                t.kind = .other;
                if (t.size == 0) t.size = 8;
            },
            else => {},
        }
        return t;
    }
    return error.Malformed;
}

/// Of a structure that is only declared where the type is, the entry with its members, which
/// another unit has.
fn complete(d: *Dwarf, t: Type) Error!Type {
    if (t.kind != .structure and t.kind != .@"union") return t;
    var e: Entry = .{};
    const u = try d.entryAt(t.entry, &e);
    if (e.get(.declaration) == null) return t;
    const name = d.string(u, e.get(.name) orelse return t) orelse return t;
    const tag = e.tag;
    const at = (try d.definition(name)) orelse return t;
    _ = try d.entryAt(at, &e);
    if (e.tag != tag) return t;
    return typeWithin(d, at, 0);
}

pub const Value = struct {
    /// The entry of its type as declared; 0 for void.
    type: u64,
    place: Place,
    /// For a bit field: where in the place it starts, and how many bits it has.
    bit: u64 = 0,
    bits: u64 = 0,

    pub const Place = union(enum) {
        memory: u64,
        /// Put together from registers and constants.
        bytes: struct { b: []const u8, known: []const State },
        optimized_out,
        /// It points to an object that has no address any more.
        implicit_pointer,

        pub fn known(arena: Allocator, b: []const u8) Allocator.Error!Place {
            const states = try arena.alloc(State, b.len);
            @memset(states, .known);
            return .{ .bytes = .{ .b = b, .known = states } };
        }
    };

    /// Of a byte: the compiler may keep only parts of an object.
    const State = enum { gone, known, pointer };

    fn at(v: Value, offset: u64, t: u64) Value {
        return .{ .type = t, .place = switch (v.place) {
            .memory => |a| .{ .memory = a +% offset },
            .bytes => |x| .{ .bytes = .{ .b = x.b[@intCast(@min(offset, x.b.len))..], .known = x.known[@intCast(@min(offset, x.known.len))..] } },
            else => v.place,
        } };
    }
};

/// What a function returns; null for nothing.
pub fn returnType(d: *Dwarf, function: u64) Error!?u64 {
    var e: Entry = .{};
    const u = try d.entryAt(function, &e);
    const x = try inherited(d, u, &e, .type) orelse return null;
    return d.reference(x[0], x[1]) orelse error.Malformed;
}

pub const Variable = struct {
    name: []const u8,
    entry: u64,
    parameter: bool,
    value: Error!Value,
};

/// The variables of the function at `level`, 0 being the innermost inlined one, and of the
/// blocks in it that the program is in: the innermost first, and in each in their order.
pub fn list(f: *const Frame, level: usize, arena: Allocator, out: *std.ArrayList(Variable)) Error!void {
    const u = try f.d.unitAt(f.pc) orelse return;
    var scopes: std.ArrayList(dwarf.Scope) = .empty;
    try f.d.scopesAt(u, f.pc, arena, &scopes);
    if (scopes.items.len == 0) return;
    const base = frameBase(f, u, scopes.items[0].entry, arena) catch null;
    var here: usize = 0;
    var i = scopes.items.len;
    while (i > 0) {
        i -= 1;
        const s = scopes.items[i];
        if (here == level) try listScope(f, u, s.entry, base, arena, out);
        if (s.kind != .block) here += 1;
        if (here > level) break;
    }
}

fn listScope(f: *const Frame, u: *Unit, scope: u64, base: ?u64, arena: Allocator, out: *std.ArrayList(Variable)) Error!void {
    var e: Entry = .{};
    _ = try f.d.entryAt(scope, &e);
    const origin: ?u64 = if (e.get(.abstract_origin)) |v| f.d.reference(u, v) else null;
    var origins: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var it = try Children.of(f.d, u, scope);
    while (try it.next(&e)) {
        if (e.get(.abstract_origin)) |v| if (f.d.reference(u, v)) |x| try origins.put(arena, x, {});
        try add(f, &e, valueOf(f, u, &e, base, arena), arena, out);
    }
    // What the inlined function has and this copy of it does not mention.
    const from = origin orelse return;
    const owner = f.d.unitOf(from) orelse return error.Malformed;
    it = try Children.of(f.d, owner, from);
    while (try it.next(&e)) if (!origins.contains(e.at)) {
        const value: Error!Value = if (typeOf(f.d, owner, &e)) |t|
            (if (e.get(.const_value)) |v| constant(f.d, t, v, arena) else .{ .type = t, .place = .optimized_out })
        else |x|
            x;
        try add(f, &e, value, arena, out);
    };
}

fn add(f: *const Frame, e: *const Entry, value: Error!Value, arena: Allocator, out: *std.ArrayList(Variable)) Error!void {
    const name = f.d.nameOf(e.at) catch return;
    if (name.name.len != 0) try out.append(arena, .{ .name = name.name, .entry = e.at, .parameter = e.tag == TAG.formal_parameter, .value = value });
}

/// The variables and parameters directly in a function or block.
const Children = struct {
    w: dwarf.Walker,
    depth: usize = 1,

    fn of(d: *Dwarf, u: *Unit, scope: u64) Error!Children {
        var c: Children = .{ .w = try d.walk(u, scope) };
        var e: Entry = .{};
        if (try c.w.next(&e) != .entry or !e.children) c.depth = 0;
        return c;
    }

    fn next(c: *Children, e: *Entry) Error!bool {
        while (c.depth > 0) switch (try c.w.next(e)) {
            .end => break,
            .up => c.depth -= 1,
            .entry => {
                const own = c.depth == 1;
                if (e.children) c.depth += 1;
                // "extern int x;" in a function: the variable is somewhere else.
                if (own and (e.tag == TAG.variable or e.tag == TAG.formal_parameter) and e.get(.declaration) == null) return true;
            },
        };
        return false;
    }
};

/// An attribute of the entry, or of the one that it was made from.
fn inherited(d: *Dwarf, unit: *Unit, first: *const Entry, at: dwarf.At) Error!?struct { *Unit, dwarf.Value } {
    var u = unit;
    var e = first.*;
    for (0..hops_max) |_| {
        if (e.get(at)) |v| return .{ u, v };
        const next = e.get(.abstract_origin) orelse e.get(.specification) orelse return null;
        u = try d.entryAt(d.reference(u, next) orelse return error.Malformed, &e);
    }
    return null;
}

fn typeOf(d: *Dwarf, u: *Unit, e: *const Entry) Error!u64 {
    const x = try inherited(d, u, e, .type) orelse return error.NoType;
    return d.reference(x[0], x[1]) orelse error.Malformed;
}

/// The value of a variable or parameter by its entry.
fn valueOf(f: *const Frame, u: *Unit, e: *const Entry, base: ?u64, arena: Allocator) Error!Value {
    const d = f.d;
    const t = try typeOf(d, u, e);
    if (try inherited(d, u, e, .const_value)) |x| return constant(d, t, x[1], arena);
    const location = try inherited(d, u, e, .location) orelse return .{ .type = t, .place = .optimized_out };
    const code = try locationOf(d, location[0], location[1], f.pc) orelse return .{ .type = t, .place = .optimized_out };
    var asked: Asked = .{ .f = f, .u = location[0], .arena = arena };
    var c = f.context(&asked);
    c.frame_base = base;
    var pieces: [pieces_max]expression.Piece = undefined;
    const p = try expression.run(code, &c, &pieces);
    return .{ .type = t, .place = try gather(f, t, p, arena) };
}

fn constant(d: *Dwarf, t: u64, v: dwarf.Value, arena: Allocator) Error!Value {
    var b: []u8 = undefined;
    if (v.isBlock() or v.form == FORM.data16) {
        b = try arena.dupe(u8, v.b);
    } else if (v.form == FORM.string or v.form == FORM.strp or v.form == FORM.line_strp) {
        b = try arena.dupe(u8, v.b);
    } else {
        const size = (try typeAt(d, t)).size;
        b = try arena.alloc(u8, @intCast(@min(@max(size, 1), 16)));
        std.mem.writeInt(i128, (try wide(arena, &b)), v.signed(), .little);
    }
    return .{ .type = t, .place = try .known(arena, b) };
}

/// Sixteen bytes of which `b` becomes the first ones.
fn wide(arena: Allocator, b: *[]u8) Error!*[16]u8 {
    const x = try arena.create([16]u8);
    b.* = x[0..b.len];
    return x;
}

/// Makes one object of its pieces.
fn gather(f: *const Frame, t: u64, pieces: []const expression.Piece, arena: Allocator) Error!Value.Place {
    if (pieces.len == 0) return .optimized_out;
    if (pieces.len == 1 and pieces[0].size == 0) switch (pieces[0].at) {
        .address => |a| return .{ .memory = a },
        .optimized_out => return .optimized_out,
        .implicit_pointer => return .implicit_pointer,
        else => {},
    };
    const size = try sizeOf(f, t, arena);
    if (size > object_max) return error.TooLarge;
    const b = try arena.alloc(u8, @intCast(size));
    const known = try arena.alloc(Value.State, b.len);
    @memset(b, 0);
    @memset(known, .gone);
    // In bits: bit fields may have pieces of their own.
    const total = size * 8;
    var at: u64 = 0;
    var any = false;
    for (pieces) |p| {
        if (at >= total) break;
        const n = if (p.size == 0) total - at else @min(p.size, total - at);
        defer at += n;
        const state: Value.State = switch (p.at) {
            .optimized_out => continue,
            .implicit_pointer => .pointer,
            else => .known,
        };
        const first: usize = @intCast(at / 8);
        const states = known[first..@intCast((at + n + 7) / 8)];
        if (state == .pointer) {
            @memset(states, state);
            any = true;
            continue;
        }
        const from = try arena.alloc(u8, @intCast((p.offset % 8 + n + 7) / 8));
        @memset(from, 0);
        const skip = p.offset / 8;
        const have = switch (p.at) {
            .address => |a| if (f.memory.read(a +% skip, from)) from.len else 0,
            .register => |r| h: {
                var full: [16]u8 = @splat(0);
                if (f.registers.get(r)) |x| {
                    std.mem.writeInt(u64, full[0..8], x, .little);
                    break :h part(from, full[0..8], skip);
                }
                full = vector(f, r) orelse break :h 0;
                break :h part(from, &full, skip);
            },
            .value => |x| h: {
                var full: [8]u8 = undefined;
                std.mem.writeInt(u64, &full, x, .little);
                break :h part(from, &full, skip);
            },
            .bytes => |x| part(from, x, skip),
            .optimized_out, .implicit_pointer => unreachable,
        };
        if (have == 0) continue;
        any = true;
        if (at % 8 == 0 and p.offset % 8 == 0 and n % 8 == 0) {
            @memcpy(b[first..][0..from.len], from);
            @memset(states[0..have], .known);
            continue;
        }
        var i: u64 = 0;
        while (i < n) : (i += 1) {
            const source = p.offset % 8 + i;
            if (source / 8 >= have) break;
            const bit = from[@intCast(source / 8)] >> @intCast(source % 8) & 1;
            const to = at + i;
            b[@intCast(to / 8)] |= bit << @intCast(to % 8);
            known[@intCast(to / 8)] = .known;
        }
    }
    if (any) return .{ .bytes = .{ .b = b, .known = known } };
    // What a register had is lost when a called function may have used it.
    return .optimized_out;
}

/// Copies what there is, and says how much that is.
fn part(to: []u8, from: []const u8, skip: u64) usize {
    if (skip >= from.len) return 0;
    const x = from[@intCast(skip)..];
    const n = @min(to.len, x.len);
    @memcpy(to[0..n], x[0..n]);
    return n;
}

/// By DWARF number: xmm0 to xmm15 are 17 to 32, v0 to v31 are 64 to 95.
fn vector(f: *const Frame, r: u64) ?[16]u8 {
    const v = f.vectors orelse return null;
    const first: u64, const count: u64 = switch (f.registers.arch) {
        .x86_64 => .{ 17, 16 },
        .aarch64 => .{ 64, 32 },
        .other => return null,
    };
    if (r < first or r - first >= count) return null;
    return v[@intCast(r - first)];
}

/// How many elements an array has in each dimension; null when that is not known.
fn dimensions(f: *const Frame, array: u64, out: *[8]?u64, arena: Allocator) Error![]?u64 {
    const d = f.d;
    const u = d.unitOf(array) orelse return error.Malformed;
    var w = try d.walk(u, array);
    var e: Entry = .{};
    if (try w.next(&e) != .entry or !e.children) return out[0..0];
    var n: usize = 0;
    var depth: usize = 1;
    while (depth > 0) switch (try w.next(&e)) {
        .end => break,
        .up => depth -= 1,
        .entry => {
            if (depth == 1 and n < out.len) {
                if (e.tag == TAG.subrange_type) {
                    out[n] = null;
                    if (e.get(.count)) |v| {
                        out[n] = bound(f, u, v, arena) catch null;
                    } else if (e.get(.upper_bound)) |v| if (bound(f, u, v, arena) catch null) |x| {
                        // -1 is an array without elements.
                        out[n] = x +% 1 -% (e.number(.lower_bound) orelse 0);
                    };
                    n += 1;
                } else if (e.tag == TAG.enumeration_type) {
                    out[n] = null;
                    n += 1;
                }
            }
            if (e.children) depth += 1;
        },
    };
    return out[0..n];
}

/// A constant, or for an array whose size the program decides an expression or a variable.
fn bound(f: *const Frame, u: *Unit, v: dwarf.Value, arena: Allocator) Error!u64 {
    if (v.isConstant()) return @bitCast(v.signed());
    if (v.isBlock()) {
        var asked: Asked = .{ .f = f, .u = u, .arena = arena };
        var c = f.context(&asked);
        c.frame_base = currentBase(f, arena);
        const x = try expression.value(v.b, &c);
        return x;
    }
    const at = f.d.reference(u, v) orelse return error.Unsupported;
    var e: Entry = .{};
    const owner = try f.d.entryAt(at, &e);
    // The length of an array is not an array, whose length might be this one.
    if ((try typeAt(f.d, try typeOf(f.d, owner, &e))).kind == .array) return error.Malformed;
    const x = try valueOf(f, owner, &e, currentBase(f, arena), arena);
    return @bitCast(try integer(f, x));
}

fn currentBase(f: *const Frame, arena: Allocator) ?u64 {
    const u = (f.d.unitAt(f.pc) catch return null) orelse return null;
    var scopes: std.ArrayList(dwarf.Scope) = .empty;
    f.d.scopesAt(u, f.pc, arena, &scopes) catch return null;
    if (scopes.items.len == 0) return null;
    return frameBase(f, u, scopes.items[0].entry, arena) catch null;
}

fn sizeOf(f: *const Frame, entry: u64, arena: Allocator) Error!u64 {
    const t = try complete(f.d, try typeAt(f.d, entry));
    if (t.kind != .array or t.size != 0) return t.size;
    var b: [8]?u64 = undefined;
    var size = (try complete(f.d, try typeAt(f.d, t.target orelse return error.NoType))).size;
    for (try dimensions(f, t.entry, &b, arena)) |n| size = std.math.mul(u64, size, n orelse 0) catch return error.TooLarge;
    return size;
}

const Read = enum { ok, gone, pointer, bad };

fn read(f: *const Frame, v: Value, out: []u8) Read {
    switch (v.place) {
        .memory => |a| return if (f.memory.read(a, out)) .ok else .bad,
        .bytes => |x| {
            if (out.len > x.b.len) return .gone;
            for (x.known[0..out.len]) |k| switch (k) {
                .known => {},
                .gone => return .gone,
                .pointer => return .pointer,
            };
            @memcpy(out, x.b[0..out.len]);
            return .ok;
        },
        .implicit_pointer => return .pointer,
        .optimized_out => return .gone,
    }
}

/// Up to 16 bytes, or the bits of a bit field, in the low bits.
fn scalar(f: *const Frame, v: Value, size: u64) error{ BadAddress, OptimizedOut, ImplicitPointer, Unsupported }!u128 {
    var b: [17]u8 = @splat(0);
    if (size == 0 or size > 16) return error.Unsupported;
    var n = size;
    if (v.bits != 0) {
        if (v.bits > 128 or v.bit > 7) return error.Unsupported;
        n = (v.bit + v.bits + 7) / 8;
    }
    switch (read(f, v, b[0..@intCast(n)])) {
        .ok => {},
        .gone => return error.OptimizedOut,
        .pointer => return error.ImplicitPointer,
        .bad => return error.BadAddress,
    }
    if (v.bits == 0) return std.mem.readInt(u128, b[0..16], .little);
    const x = std.mem.readInt(u136, &b, .little) >> @intCast(v.bit);
    const mask = if (v.bits == 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(v.bits)) - 1;
    return @as(u128, @truncate(x)) & mask;
}

fn extend(x: u128, bits: u64) i128 {
    if (bits == 0 or bits >= 128) return @bitCast(x);
    const shift: u7 = @intCast(128 - bits);
    return @as(i128, @bitCast(x << shift)) >> shift;
}

/// The number that a value is, for an index or an address.
pub fn integer(f: *const Frame, v: Value) Error!i64 {
    const t = try typeAt(f.d, v.type);
    const x = try scalar(f, v, @min(t.size, 8));
    const bits = if (v.bits != 0) v.bits else t.size *| 8;
    return switch (t.kind) {
        .signed, .signed_char, .enumeration => @truncate(extend(x, bits)),
        .unsigned, .unsigned_char, .boolean, .utf, .pointer, .reference => @bitCast(@as(u64, @truncate(x))),
        else => error.NotAPointer,
    };
}

pub const Printer = struct {
    f: *const Frame,
    w: *Io.Writer,
    arena: Allocator,
    /// Elements and characters that may still be written, and members.
    elements: usize = 200,
    members: usize = 2000,
    /// Bytes that may still be looked at to find elements that repeat.
    looks: u64 = 1 << 22,

    const depth_max = 8;

    pub const Failure = Io.Writer.Error || Allocator.Error;

    /// The value, or in "<>" why there is none.
    pub fn value(p: *Printer, v: Value) Failure!void {
        try p.any(v, 0);
    }

    fn any(p: *Printer, v: Value, depth: u32) Failure!void {
        p.typed(v, depth) catch |e| switch (e) {
            error.WriteFailed => |x| return x,
            error.OutOfMemory => |x| return x,
            else => |x| try p.w.writeAll(reason(x)),
        };
    }

    const Inner = Failure || Error;

    fn typed(p: *Printer, v: Value, depth: u32) Inner!void {
        const w = p.w;
        switch (v.place) {
            .optimized_out => return w.writeAll("<optimized out>"),
            .implicit_pointer => return w.writeAll("<synthetic pointer>"),
            else => {},
        }
        const t = try typeAt(p.f.d, v.type);
        const bits = if (v.bits != 0) v.bits else t.size *| 8;
        switch (t.kind) {
            .none => try w.writeAll("void"),
            .signed => try w.print("{d}", .{extend(try scalar(p.f, v, t.size), bits)}),
            .unsigned => try w.print("{d}", .{try scalar(p.f, v, t.size)}),
            .boolean => {
                const x = try scalar(p.f, v, t.size);
                if (x < 2) try w.writeAll(if (x == 1) "true" else "false") else try w.print("{d}", .{x});
            },
            .signed_char, .unsigned_char => {
                const x = try scalar(p.f, v, t.size);
                if (t.kind == .signed_char) try w.print("{d} ", .{extend(x, bits)}) else try w.print("{d} ", .{x});
                try w.writeByte('\'');
                try character(w, @truncate(x), '\'');
                try w.writeByte('\'');
            },
            .utf => {
                const x = try scalar(p.f, v, t.size);
                try w.print("{d}", .{x});
                if (x >= 0x20 and x < 0x7f) try w.print(" '{c}'", .{@as(u8, @intCast(x))});
            },
            .float => try number(w, try scalar(p.f, v, t.size), t.size, p.f.registers.arch),
            .pointer, .reference => try p.pointer(v, t),
            .enumeration => try p.enumeration(t, try scalar(p.f, v, t.size), bits),
            .structure, .@"union" => {
                if (depth == depth_max) return w.writeAll("{...}");
                try p.structure(v, try complete(p.f.d, t), depth);
            },
            .array => {
                if (depth == depth_max) return w.writeAll("{...}");
                var b: [8]?u64 = undefined;
                const n = try dimensions(p.f, t.entry, &b, p.arena);
                try p.array(v, t.target orelse return error.NoType, n, depth);
            },
            .function => {
                const a = switch (v.place) {
                    .memory => |a| a,
                    else => return error.Unsupported,
                };
                try w.print("0x{x}", .{a});
                try p.functionName(a);
            },
            .other => {
                if (t.size == 0 or t.size > 16) return error.Unsupported;
                try w.print("0x{x}", .{try scalar(p.f, v, t.size)});
            },
        }
    }

    fn functionName(p: *Printer, a: u64) Inner!void {
        const h = p.f.host;
        const get = h.function orelse return;
        if (get(h.ctx orelse return, a)) |n| {
            try p.w.writeAll(" <");
            try visible(p.w, n);
            try p.w.writeByte('>');
        }
    }

    fn pointer(p: *Printer, v: Value, t: Type) Inner!void {
        const a: u64 = @truncate(try scalar(p.f, v, t.size));
        if (t.kind == .reference) try p.w.writeByte('@');
        try p.w.print("0x{x}", .{a});
        if (a == 0 or t.target == null) return;
        const to = typeAt(p.f.d, t.target.?) catch return;
        switch (to.kind) {
            .function => try p.functionName(a),
            .signed_char, .unsigned_char => if (to.size == 1) {
                const start = p.elements;
                var c: [1]u8 = undefined;
                if (!p.f.memory.read(a, &c)) return;
                try p.w.writeAll(" \"");
                var i: u64 = 0;
                while (true) : (i += 1) {
                    if (p.elements == 0) {
                        try p.w.writeAll("\"...");
                        break;
                    }
                    if (!p.f.memory.read(a +% i, &c) or c[0] == 0) {
                        try p.w.writeByte('"');
                        break;
                    }
                    p.elements -= 1;
                    try character(p.w, c[0], '"');
                }
                // The next string has a right to its own.
                p.elements = start -| 1;
            },
            else => {},
        }
    }

    fn enumeration(p: *Printer, t: Type, x: u128, bits: u64) Inner!void {
        const d = p.f.d;
        const w = p.w;
        const mask = if (bits >= 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(bits)) - 1;
        // A set of flags has only names for single bits, or for none.
        var flags = true;
        var signed = false;
        for (0..2) |turn| {
            const u = d.unitOf(t.entry) orelse return error.Malformed;
            var walk = try d.walk(u, t.entry);
            var e: Entry = .{};
            if (try walk.next(&e) != .entry or !e.children) break;
            var rest = x;
            var first = true;
            while (true) {
                if (try walk.next(&e) != .entry) break;
                if (e.tag != TAG.enumerator) {
                    if (e.children) break;
                    continue;
                }
                const c = e.get(.const_value) orelse continue;
                const n: u128 = @bitCast(@as(i128, c.signed()));
                if (c.signed() < 0) signed = true;
                const name = d.string(u, e.get(.name) orelse continue) orelse continue;
                if (turn == 0) {
                    if (n & mask == x) return visible(w, name);
                    if (@popCount(n & mask) > 1) flags = false;
                } else if (n & mask != 0 and rest & n & mask == n & mask) {
                    try w.writeAll(if (first) "(" else " | ");
                    try visible(w, name);
                    rest &= ~n;
                    first = false;
                }
            }
            if (turn == 0 and !flags) break;
            if (turn == 1) {
                if (first) break;
                if (rest != 0) try w.print(" | unknown: 0x{x}", .{rest});
                return w.writeByte(')');
            }
        }
        if (signed) return w.print("{d}", .{extend(x, bits)});
        if (flags and x != 0) return w.print("(unknown: 0x{x})", .{x});
        try w.print("{d}", .{x});
    }

    fn structure(p: *Printer, v: Value, t: Type, depth: u32) Inner!void {
        const d = p.f.d;
        const u = d.unitOf(t.entry) orelse return error.Malformed;
        var walk = try d.walk(u, t.entry);
        var e: Entry = .{};
        if (try walk.next(&e) != .entry) return error.Malformed;
        if (e.get(.declaration) != null) return p.w.writeAll("<incomplete type>");
        try p.w.writeByte('{');
        var level: usize = @intFromBool(e.children);
        var first = true;
        while (level > 0) switch (try walk.next(&e)) {
            .end => break,
            .up => level -= 1,
            .entry => {
                const own = level == 1;
                if (e.children) level += 1;
                if (!own or (e.tag != TAG.member and e.tag != TAG.inheritance)) continue;
                const x = try member(p.f, u, &e, v) orelse continue;
                if (!first) try p.w.writeAll(", ");
                first = false;
                if (p.members == 0) {
                    try p.w.writeAll("...");
                    break;
                }
                p.members -= 1;
                const name = if (e.get(.name)) |n| d.string(u, n) orelse "" else "";
                if (e.tag == TAG.inheritance) {
                    try p.w.writeByte('<');
                    try typeName(d, x.type, p.w);
                    try p.w.writeAll("> = ");
                } else if (name.len != 0) {
                    try visible(p.w, name);
                    try p.w.writeAll(" = ");
                }
                try p.any(x, depth + 1);
            },
        };
        try p.w.writeByte('}');
    }

    fn array(p: *Printer, v: Value, item: u64, counts: []const ?u64, depth: u32) Inner!void {
        const w = p.w;
        const t = try complete(p.f.d, try typeAt(p.f.d, item));
        var size = if (t.kind == .array) try sizeOf(p.f, item, p.arena) else t.size;
        const inner = if (counts.len > 1) counts[1..] else &.{};
        for (inner) |n| size = std.math.mul(u64, size, n orelse 0) catch return error.TooLarge;
        const count = if (counts.len == 0) null else counts[0];
        const n = count orelse return w.writeAll("<unknown length>");
        if (inner.len == 0 and t.size == 1 and (t.kind == .signed_char or t.kind == .unsigned_char)) return p.text(v, n);
        try w.writeByte('{');
        var i: u64 = 0;
        var first = true;
        var last: Io.Writer.Allocating = .init(p.arena);
        while (i < n) {
            if (!first) try w.writeAll(", ");
            first = false;
            if (p.elements == 0) {
                try w.writeAll("...");
                break;
            }
            const x = v.at(i *% size, item);
            if (inner.len != 0) {
                // A row may have no elements.
                if (p.members == 0) {
                    try w.writeAll("...");
                    break;
                }
                p.members -= 1;
                if (depth + 1 >= depth_max) try w.writeAll("{...}") else try p.array(x, item, inner, depth + 1);
                i += 1;
                continue;
            }
            p.elements -= 1;
            const same = try p.repeats(x, size, n - i);
            if (same < 10) {
                try p.any(x, depth + 1);
                i += 1;
                continue;
            }
            last.clearRetainingCapacity();
            var q: Printer = .{ .f = p.f, .w = &last.writer, .arena = p.arena, .elements = p.elements, .members = p.members, .looks = p.looks };
            try q.any(x, depth + 1);
            p.elements = q.elements;
            p.members = q.members;
            p.looks = q.looks;
            try w.print("{s} <repeats {d} times>", .{ last.written(), same });
            i += same;
        }
        try w.writeByte('}');
    }

    /// How many elements from here on are the same. Looks at a million at most.
    fn repeats(p: *Printer, v: Value, size: u64, max: u64) Inner!u64 {
        if (size == 0 or size > 256) return 1;
        var a: [256]u8 = undefined;
        var b: [4096]u8 = undefined;
        const one = a[0..@intCast(size)];
        const state = read(p.f, v, one);
        if (state != .ok) {
            if (state != .gone or v.place != .bytes) return 1;
            const known = v.place.bytes.known;
            var n: u64 = 1;
            while (n < max and (n + 1) * size <= known.len and std.mem.allEqual(Value.State, known[@intCast(n * size)..][0..@intCast(size)], .gone)) n += 1;
            return n;
        }
        const limit = @min(max, 1 << 20);
        const step = b.len / size;
        var n: u64 = 1;
        while (n < limit) {
            const k: usize = @intCast(@min(step, limit - n));
            if (p.looks < k * size) return n;
            p.looks -= k * size;
            const chunk = b[0..@intCast(k * size)];
            // Near the end of what can be read, one by one.
            const got = if (read(p.f, v.at(n * size, v.type), chunk) == .ok) chunk else if (read(p.f, v.at(n * size, v.type), b[0..@intCast(size)]) == .ok) b[0..@intCast(size)] else return n;
            var at: usize = 0;
            while (at < got.len) : (at += one.len) {
                if (!std.mem.eql(u8, one, got[at..][0..one.len])) return n;
                n += 1;
            }
        }
        return n;
    }

    /// An array of characters: a string if all behind its first zero is zero as well.
    fn text(p: *Printer, v: Value, n: u64) Inner!void {
        const w = p.w;
        var b: [256]u8 = undefined;
        const shown = b[0..@intCast(@min(n, 200))];
        switch (read(p.f, v, shown)) {
            .ok => {},
            .gone => return error.OptimizedOut,
            .pointer => return error.ImplicitPointer,
            .bad => return error.BadAddress,
        }
        var end = shown.len;
        while (end > 0 and shown[end - 1] == 0) end -= 1;
        try w.writeByte('"');
        for (shown[0..end]) |c| try character(w, c, '"');
        try w.writeByte('"');
        if (n > shown.len) try w.writeAll("...");
    }
};

fn reason(e: Error) []const u8 {
    return switch (e) {
        // A register that a called function may have used, or a caller that does not tell.
        error.OptimizedOut, error.Unavailable => "<optimized out>",
        error.ImplicitPointer => "<synthetic pointer>",
        error.BadAddress => "<cannot read memory>",
        error.NoType => "<no type>",
        error.TooLarge => "<too large>",
        error.Unsupported => "<not supported>",
        else => "<damaged debugging information>",
    };
}

/// Why a variable has no value.
pub fn explain(e: Error) []const u8 {
    return reason(e);
}

/// The member that `e` describes, or null for one that is not in the object.
fn member(f: *const Frame, u: *Unit, e: *const Entry, v: Value) Error!?Value {
    // A static member of C++.
    if (e.get(.external) != null or e.get(.declaration) != null) return null;
    const t = f.d.reference(u, e.get(.type) orelse return error.NoType) orelse return error.Malformed;
    var offset: u64 = 0;
    if (e.get(.data_member_location)) |x| {
        if (x.isBlock()) {
            // The place of a virtual base depends on the object.
            const base = switch (v.place) {
                .memory => |a| a,
                else => 0,
            };
            var c: expression.Context = .{ .registers = f.registers, .memory = f.memory, .initial = base, .address_size = u.address_size, .version = u.version, .wide = u.wide };
            offset = try expression.value(x.b, &c) -% base;
        } else offset = x.n;
    }
    const bits = e.number(.bit_size) orelse return v.at(offset, t);
    var bit: u64 = 0;
    if (e.number(.data_bit_offset)) |x| {
        bit = x;
    } else if (e.number(.bit_offset)) |x| {
        const storage = e.number(.byte_size) orelse (try typeAt(f.d, t)).size;
        // It counts from the highest bit of the storage.
        bit = std.math.sub(u64, storage *| 8, x +| bits) catch return error.Unsupported;
    }
    offset +%= bit / 8;
    var m = v.at(offset, t);
    m.bit = bit % 8;
    m.bits = bits;
    return if (bits == 0) null else m;
}

/// The member of a structure by name, also from anonymous members and base classes.
pub fn field(f: *const Frame, v: Value, name: []const u8) Error!Value {
    var looks: u32 = 100_000;
    return (try fieldWithin(f, v, name, 0, &looks)) orelse error.NoSuchName;
}

fn fieldWithin(f: *const Frame, v: Value, name: []const u8, depth: u32, looks: *u32) Error!?Value {
    const t = try complete(f.d, try typeAt(f.d, v.type));
    if (t.kind != .structure and t.kind != .@"union") return error.NotAStructure;
    if (depth == 8) return null;
    const u = f.d.unitOf(t.entry) orelse return error.Malformed;
    var w = try f.d.walk(u, t.entry);
    var e: Entry = .{};
    if (try w.next(&e) != .entry or !e.children) return null;
    var level: usize = 1;
    while (level > 0) switch (try w.next(&e)) {
        .end => break,
        .up => level -= 1,
        .entry => {
            if (looks.* == 0) return error.TooMuchWork;
            looks.* -= 1;
            const own = level == 1;
            if (e.children) level += 1;
            if (!own or (e.tag != TAG.member and e.tag != TAG.inheritance)) continue;
            const x = try member(f, u, &e, v) orelse continue;
            if (e.get(.name)) |n| {
                if (std.mem.eql(u8, f.d.string(u, n) orelse "", name)) return x;
            } else if (fieldWithin(f, x, name, depth + 1, looks) catch |e2| if (e2 == error.TooMuchWork) return error.TooMuchWork else null) |y| return y;
        },
    };
    return null;
}

/// What a pointer points to.
pub fn dereference(f: *const Frame, v: Value, arena: Allocator) Error!Value {
    const t = try typeAt(f.d, v.type);
    if (t.kind == .array) return element(f, v, 0, arena);
    if (t.kind != .pointer and t.kind != .reference) return error.NotAPointer;
    return .{ .type = t.target orelse 0, .place = .{ .memory = @bitCast(try integer(f, v)) } };
}

/// An element of an array or behind a pointer.
pub fn element(f: *const Frame, v: Value, i: i64, arena: Allocator) Error!Value {
    const t = try typeAt(f.d, v.type);
    if (t.kind == .pointer) {
        const to = try dereference(f, v, arena);
        const size = try sizeOf(f, to.type, arena);
        return to.at(@as(u64, @bitCast(i)) *% @max(size, 1), to.type);
    }
    if (t.kind != .array) return error.NotAPointer;
    const target = t.target orelse return error.NoType;
    var b: [8]?u64 = undefined;
    const n = try dimensions(f, t.entry, &b, arena);
    // One index of several leads to a row, which has no type of its own.
    if (n.len > 1) return error.Unsupported;
    if (v.place == .bytes and i < 0) return error.Unavailable;
    return v.at(@as(u64, @bitCast(i)) *% try sizeOf(f, target, arena), target);
}

/// Finds a variable by name: of the function first, then of the unit, then of all others.
pub fn find(f: *const Frame, level: usize, name: []const u8, arena: Allocator) Error!Value {
    var locals: std.ArrayList(Variable) = .empty;
    try list(f, level, arena, &locals);
    for (locals.items) |x| if (std.mem.eql(u8, x.name, name)) return x.value;
    // The compiler may have left out where it is; another unit can still have the name.
    var lost: ?Error = null;
    const own = try f.d.unitAt(f.pc);
    if (own) |u| if (try global(f, u, name, arena, &lost)) |v| return v;
    for (f.d.units) |*u| {
        if (u == own) continue;
        if (global(f, u, name, arena, &lost) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => null,
        }) |v| return v;
    }
    return lost orelse error.NoSuchName;
}

fn global(f: *const Frame, u: *Unit, name: []const u8, arena: Allocator, lost: *?Error) Error!?Value {
    var w = try f.d.walk(u, u.root);
    var e: Entry = .{};
    // Levels that are not looked into: everything but the unit and its namespaces.
    var depth: usize = 0;
    var closed: usize = 0;
    while (true) switch (try w.next(&e)) {
        .end => return null,
        .up => {
            if (closed > 0) closed -= 1 else depth -|= 1;
            if (depth == 0) return null;
        },
        .entry => {
            if (closed == 0 and e.tag == TAG.variable and e.get(.declaration) == null) {
                const n = try f.d.nameOf(e.at);
                if (std.mem.eql(u8, n.name, name) or n.linkage.len != 0 and std.mem.eql(u8, n.linkage, name)) {
                    if (e.get(.location) != null or e.get(.const_value) != null) {
                        return valueOf(f, u, &e, null, arena) catch |x| {
                            if (x == error.OutOfMemory) return x;
                            lost.* = x;
                            return null;
                        };
                    }
                    if (lost.* == null) lost.* = error.NoPlace;
                }
            }
            if (!e.children) {
                if (depth == 0) return null;
                continue;
            }
            if (closed > 0 or (depth > 0 and e.tag != TAG.namespace)) closed += 1 else depth += 1;
        },
    };
}

/// A path to a value, as in C: `a.b->c[2]`, `*p`, `&x`, `x[i]`. Registers are written `$rax`.
pub const Path = struct {
    f: *const Frame,
    level: usize,
    arena: Allocator,
    s: []const u8,
    at: usize = 0,
    depth: u32 = 0,

    pub const Result = union(enum) {
        value: Value,
        number: i64,
        /// Of this value, which is in memory.
        address: Value,

        /// As a whole number.
        pub fn integer(r: Result, f: *const Frame) Error!i64 {
            return switch (r) {
                .value => |v| variables.integer(f, v),
                .number => |n| n,
                .address => |v| @bitCast(v.place.memory),
            };
        }
    };

    pub fn evaluate(f: *const Frame, level: usize, text: []const u8, arena: Allocator) Error!Result {
        var p: Path = .{ .f = f, .level = level, .arena = arena, .s = text };
        const r = try p.unary();
        p.space();
        return if (p.at == text.len) r else error.NotAnExpression;
    }

    fn space(p: *Path) void {
        while (p.at < p.s.len and (p.s[p.at] == ' ' or p.s[p.at] == '\t')) p.at += 1;
    }

    fn eat(p: *Path, x: []const u8) bool {
        p.space();
        if (!std.mem.startsWith(u8, p.s[p.at..], x)) return false;
        p.at += x.len;
        return true;
    }

    fn word(p: *Path) []const u8 {
        p.space();
        const start = p.at;
        while (p.at < p.s.len) : (p.at += 1) switch (p.s[p.at]) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', 0x80...0xff => {},
            // Zig writes the names of its packages with dots, which are quoted for that.
            else => break,
        };
        return p.s[start..p.at];
    }

    fn unary(p: *Path) Error!Result {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 32) return error.NotAnExpression;
        if (p.eat("*")) return .{ .value = try p.pointed(try p.unary()) };
        if (p.eat("&")) {
            const v = try p.valueOnly(try p.unary());
            return if (v.place == .memory and v.bits == 0) .{ .address = v } else error.NotAPointer;
        }
        return p.postfix();
    }

    fn valueOnly(_: *Path, r: Result) Error!Value {
        return switch (r) {
            .value => |v| v,
            .number, .address => error.NotAPointer,
        };
    }

    fn pointed(p: *Path, r: Result) Error!Value {
        return if (r == .address) r.address else dereference(p.f, try p.valueOnly(r), p.arena);
    }

    fn postfix(p: *Path) Error!Result {
        var r = try p.primary();
        while (true) {
            if (p.eat("->")) {
                // Not in one step: the tag of the result is written before its value.
                const v = try field(p.f, try p.pointed(r), p.word());
                r = .{ .value = v };
            } else if (p.eat(".")) {
                const v = try field(p.f, try p.valueOnly(r), p.word());
                r = .{ .value = v };
            } else if (p.eat("[")) {
                const v = try p.valueOnly(r);
                const i = try (try p.unary()).integer(p.f);
                if (!p.eat("]")) return error.NotAnExpression;
                const x = try element(p.f, v, i, p.arena);
                r = .{ .value = x };
            } else return r;
        }
    }

    fn primary(p: *Path) Error!Result {
        if (p.eat("(")) {
            const r = try p.unary();
            return if (p.eat(")")) r else error.NotAnExpression;
        }
        if (p.eat("$")) {
            const name = p.word();
            const regs = p.f.registers;
            for (machine.registerNames(regs.arch), 0..) |n, i| if (std.mem.eql(u8, n, name)) return .{ .number = @bitCast(regs.get(i) orelse return error.Unavailable) };
            const alias = if (std.mem.eql(u8, name, "pc")) machine.pcNumber(regs.arch) else if (std.mem.eql(u8, name, "sp")) machine.spNumber(regs.arch) else if (std.mem.eql(u8, name, "fp")) machine.fpNumber(regs.arch) else return error.NoSuchName;
            return .{ .number = @bitCast(regs.get(alias) orelse return error.Unavailable) };
        }
        const negative = p.eat("-");
        const w = p.word();
        if (w.len == 0) return error.NotAnExpression;
        if (std.ascii.isDigit(w[0])) {
            const n = std.fmt.parseInt(u64, w, 0) catch return error.NotAnExpression;
            return .{ .number = @bitCast(if (negative) 0 -% n else n) };
        }
        if (negative) return error.NotAnExpression;
        return .{ .value = try find(p.f, p.level, w, p.arena) };
    }
};

/// The name of a type as C writes it.
pub fn typeName(d: *Dwarf, entry: u64, w: *Io.Writer) Io.Writer.Error!void {
    // A function may have parameters of its own type. Each step may be one call deeper.
    var steps: u32 = 200;
    before(d, entry, w, &steps) catch |e| switch (e) {
        error.WriteFailed => |x| return x,
        else => try w.writeAll("?"),
    };
    after(d, entry, w, &steps) catch |e| switch (e) {
        error.WriteFailed => |x| return x,
        else => {},
    };
}

/// What stands on the left of the declared name.
fn before(d: *Dwarf, entry: u64, w: *Io.Writer, steps: *u32) (Error || Io.Writer.Error)!void {
    if (steps.* == 0) return error.Malformed;
    steps.* -= 1;
    if (entry == 0) return w.writeAll("void");
    var e: Entry = .{};
    const u = try d.entryAt(entry, &e);
    const target: u64 = if (e.get(.type)) |v| d.reference(u, v) orelse return error.Malformed else 0;
    const name = if (e.get(.name)) |v| d.string(u, v) orelse "" else "";
    // DW_LANG_C and its versions: the others need no keyword.
    const c = switch (u.language) {
        1, 2, 0xc, 0x1d, 0x2c => true,
        else => false,
    };
    switch (e.tag) {
        TAG.pointer_type, TAG.reference_type, TAG.rvalue_reference_type => {
            try before(d, target, w, steps);
            const t = typeAt(d, target) catch Type{ .kind = .other, .entry = 0, .size = 0 };
            const direct = try directTag(d, target);
            if (t.kind == .function and direct == TAG.subroutine_type) try w.writeAll(" (") else if (direct == TAG.array_type) try w.writeByte('(') else if (direct != TAG.pointer_type) try w.writeByte(' ');
            try w.writeAll(if (e.tag == TAG.pointer_type) "*" else if (e.tag == TAG.reference_type) "&" else "&&");
        },
        TAG.const_type, TAG.volatile_type, TAG.restrict_type, TAG.atomic_type => {
            const q = switch (e.tag) {
                TAG.const_type => "const",
                TAG.volatile_type => "volatile",
                TAG.restrict_type => "restrict",
                else => "_Atomic",
            };
            // A pointer that is const: the word comes after the star.
            if (try directTag(d, target) == TAG.pointer_type) {
                try before(d, target, w, steps);
                try w.print(" {s}", .{q});
            } else {
                try w.print("{s} ", .{q});
                try before(d, target, w, steps);
            }
        },
        TAG.array_type => {
            try before(d, target, w, steps);
            if (try directTag(d, target) != TAG.array_type) try w.writeByte(' ');
        },
        TAG.subroutine_type => try before(d, target, w, steps),
        else => {
            if (c) switch (e.tag) {
                TAG.structure_type => try w.writeAll("struct "),
                TAG.union_type => try w.writeAll("union "),
                TAG.enumeration_type => try w.writeAll("enum "),
                else => {},
            };
            try visible(w, if (name.len != 0) name else "{...}");
        },
    }
}

fn directTag(d: *Dwarf, entry: u64) Error!u16 {
    if (entry == 0) return 0;
    var e: Entry = .{};
    _ = try d.entryAt(entry, &e);
    return e.tag;
}

/// What stands on the right of it.
fn after(d: *Dwarf, entry: u64, w: *Io.Writer, steps: *u32) (Error || Io.Writer.Error)!void {
    if (entry == 0) return;
    if (steps.* == 0) return error.Malformed;
    steps.* -= 1;
    var e: Entry = .{};
    const u = try d.entryAt(entry, &e);
    const target: u64 = if (e.get(.type)) |v| d.reference(u, v) orelse return error.Malformed else 0;
    switch (e.tag) {
        TAG.pointer_type, TAG.reference_type, TAG.rvalue_reference_type => {
            const direct = try directTag(d, target);
            if (direct == TAG.subroutine_type or direct == TAG.array_type) try w.writeByte(')');
            try after(d, target, w, steps);
        },
        TAG.const_type, TAG.volatile_type, TAG.restrict_type, TAG.atomic_type => try after(d, target, w, steps),
        TAG.array_type, TAG.subroutine_type => {
            const array = e.tag == TAG.array_type;
            if (!array) try w.writeByte('(');
            var walk = try d.walk(u, entry);
            _ = try walk.next(&e);
            var level: usize = @intFromBool(e.children);
            var first = true;
            while (level > 0) switch (try walk.next(&e)) {
                .end => break,
                .up => level -= 1,
                .entry => {
                    const own = level == 1;
                    if (e.children) level += 1;
                    if (!own) continue;
                    if (array and e.tag == TAG.subrange_type) {
                        const n: ?u64 = if (e.get(.count)) |v| (if (v.isConstant()) v.n else null) else if (e.get(.upper_bound)) |v| (if (v.isConstant()) @as(u64, @bitCast(v.signed())) +% 1 else null) else null;
                        if (n) |x| try w.print("[{d}]", .{x}) else try w.writeAll("[]");
                    } else if (!array and (e.tag == TAG.formal_parameter or e.tag == TAG.unspecified_parameters)) {
                        if (!first) try w.writeAll(", ");
                        first = false;
                        if (e.tag == TAG.unspecified_parameters) {
                            try w.writeAll("...");
                        } else {
                            const x: u64 = if (e.get(.type)) |v| d.reference(u, v) orelse return error.Malformed else 0;
                            try before(d, x, w, steps);
                            try after(d, x, w, steps);
                        }
                    }
                },
            };
            if (!array) try w.writeAll(if (first) "void)" else ")");
            try after(d, target, w, steps);
        },
        else => {},
    }
}

/// A name from the file: control characters are shown, not obeyed.
fn visible(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.print("{f}", .{terminal.shown(s)});
}

fn character(w: *Io.Writer, c: u8, quote: u8) Io.Writer.Error!void {
    switch (c) {
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        7 => try w.writeAll("\\a"),
        8 => try w.writeAll("\\b"),
        0x0b => try w.writeAll("\\v"),
        0x0c => try w.writeAll("\\f"),
        0x1b => try w.writeAll("\\033"),
        else => if (c == quote) try w.writeAll(&.{ '\\', c }) else if (c >= 0x20 and c < 0x7f) try w.writeByte(c) else try w.print("\\{o:0>3}", .{c}),
    }
}

/// The shortest digits that are this number.
fn number(w: *Io.Writer, x: u128, size: u64, arch: machine.Arch) (Error || Io.Writer.Error)!void {
    switch (size) {
        2 => try float(w, f16, @bitCast(@as(u16, @truncate(x)))),
        4 => try float(w, f32, @bitCast(@as(u32, @truncate(x)))),
        8 => try float(w, f64, @bitCast(@as(u64, @truncate(x)))),
        // The long double of C: 80 bits on x86, 128 elsewhere.
        16 => if (arch == .x86_64) {
            // With an exponent and without the leading bit it is no number to the processor,
            // and std.fmt cannot write it.
            if (x >> 64 & 0x7fff != 0 and x >> 63 & 1 == 0) return w.writeAll("nan");
            try float(w, f80, @bitCast(@as(u80, @truncate(x))));
        } else try float(w, f128, @bitCast(x)),
        else => return error.Unsupported,
    }
}

fn float(w: *Io.Writer, comptime T: type, x: T) Io.Writer.Error!void {
    if (std.math.isNan(x)) return w.writeAll(if (std.math.signbit(x)) "-nan" else "nan");
    if (std.math.isInf(x)) return w.writeAll(if (x < 0) "-inf" else "inf");
    const a = @abs(x);
    if (a == 0 or a >= 1e-4 and a < 1e17) try w.print("{d}", .{x}) else try w.print("{e}", .{x});
}

test "long double of x86, with encodings that no calculation makes" {
    var b: [128]u8 = undefined;
    for ([_]struct { u128, []const u8 }{
        .{ 0x3fff_8000000000000000, "1" },
        .{ 0x3fff_0000000000000000, "nan" },
        .{ 0x429b_0000000000000000, "nan" },
        .{ 0x7ffe_7fffffffffffffff, "nan" },
        .{ 0x7fff_0000000000000000, "nan" },
        .{ 0x7fff_8000000000000000, "inf" },
        .{ 0, "0" },
    }) |x| {
        var w: Io.Writer = .fixed(&b);
        try number(&w, x[0], 16, .x86_64);
        try std.testing.expectEqualStrings(x[1], w.buffered());
    }
    var prng: std.Random.DefaultPrng = .init(1);
    for (0..20_000) |i| {
        const bits = prng.random().int(u128) >> prng.random().int(u7);
        var w: Io.Writer = .fixed(&b);
        number(&w, bits, 16, if (i % 2 == 0) .x86_64 else .aarch64) catch |e| return e;
    }
}
