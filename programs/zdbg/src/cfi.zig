//! .eh_frame and .debug_frame: for each address, where the caller's registers are.
//! DWARF 5 section 6.4, and the Linux Standard Base 5.0 for .eh_frame.

const std = @import("std");
const bytes = @import("bytes.zig");
const machine = @import("machine.zig");
const CFA = std.dwarf.CFA;
const Cursor = bytes.Cursor;
const Allocator = std.mem.Allocator;

pub const Error = bytes.Error || Allocator.Error || error{Unsupported};

/// The registers that rules are kept for: those of `machine.Registers`, and AArch64's
/// RA_SIGN_STATE, which says whether the return address is signed. Rules for vector
/// registers are read and dropped.
pub const column_count = 35;
const sign_state = 34;

pub const Rule = struct {
    kind: Kind = .unspecified,
    /// An offset, or a register.
    n: i64 = 0,
    code: []const u8 = "",

    pub const Kind = enum(u8) {
        /// The function says nothing about it: the calling convention does.
        unspecified,
        /// Lost.
        undefined,
        same,
        /// Saved at the CFA plus an offset.
        offset,
        /// Is the CFA plus an offset.
        val_offset,
        register,
        /// Saved at the address an expression computes.
        expression,
        /// Is what an expression computes.
        val_expression,
    };
};

/// How to undo a frame at one address of a function.
pub const Row = struct {
    /// The canonical frame address: the caller's stack pointer before the call.
    cfa: Rule = .{},
    cfa_register: u64 = 0,
    rules: [column_count]Rule = @splat(.{}),
    return_column: u8 = 0,
    /// The frame that the kernel makes when it delivers a signal: the caller was interrupted
    /// and did not call.
    signal: bool = false,

    /// "cfa=rsp8 rip=[-8]": the CFA is rsp + 8, and rip was saved 8 bytes below it.
    pub fn describe(r: *const Row, w: *std.Io.Writer, names: []const []const u8) std.Io.Writer.Error!void {
        if (r.cfa.kind == .offset) {
            try w.print("cfa={s}{d}", .{ if (r.cfa_register < names.len) names[@intCast(r.cfa_register)] else "?", r.cfa.n });
        } else try w.print("cfa={s}", .{@tagName(r.cfa.kind)});
        for (r.rules[0..names.len], names) |x, n| switch (x.kind) {
            .unspecified => {},
            .offset => try w.print(" {s}=[{d}]", .{ n, x.n }),
            .val_offset => try w.print(" {s}={d}", .{ n, x.n }),
            else => try w.print(" {s}={s}", .{ n, @tagName(x.kind) }),
        };
        if (returnSigned(r)) try w.writeAll(" signed");
    }
};

const Flavor = enum { eh_frame, debug_frame };

const Cie = struct {
    code_align: u64,
    data_align: i64,
    return_column: u64,
    encoding: u8 = 0,
    augmented: bool = false,
    signal: bool = false,
    address_size: u8 = 8,
    code: []const u8,
};

const Fde = struct { low: u64, high: u64, reach: u64, at: u64 };

pub const Table = struct {
    flavor: Flavor,
    data: []const u8,
    /// Where the section is in memory before it is moved.
    addr: u64,
    fdes: []const Fde,

    /// Lists the functions of a section. Damaged entries are left out.
    pub fn init(arena: Allocator, scratch: Allocator, data: []const u8, addr: u64, is_eh_frame: bool) Error!Table {
        const flavor: Flavor = if (is_eh_frame) .eh_frame else .debug_frame;
        var t: Table = .{ .flavor = flavor, .data = data, .addr = addr, .fdes = &.{} };
        var cies: std.AutoHashMapUnmanaged(u64, ?Cie) = .empty;
        defer cies.deinit(scratch);
        var list: std.ArrayList(Fde) = .empty;
        defer list.deinit(scratch);
        var c: Cursor = .{ .b = data };
        while (c.left() > 0) {
            const at = c.at;
            var e = t.entry(&c) catch break orelse continue;
            const parent = e.cie orelse continue;
            const slot = try cies.getOrPut(scratch, parent);
            if (!slot.found_existing) slot.value_ptr.* = t.cieAt(parent) catch null;
            const cie = slot.value_ptr.* orelse continue;
            const r = t.range(&e.c, cie) catch continue;
            // Linkers clear the start of functions they dropped.
            if (r[0] == 0 or r[1] <= r[0]) continue;
            try list.append(scratch, .{ .low = r[0], .high = r[1], .reach = 0, .at = at });
        }
        std.mem.sort(Fde, list.items, {}, struct {
            fn before(_: void, a: Fde, b: Fde) bool {
                return a.low < b.low;
            }
        }.before);
        var reach: u64 = 0;
        for (list.items) |*f| {
            reach = @max(reach, f.high);
            f.reach = reach;
        }
        t.fdes = try arena.dupe(Fde, list.items);
        return t;
    }

    const Entry = struct {
        /// Behind the ID.
        c: Cursor,
        /// Null for a CIE.
        cie: ?u64,
        wide: bool,
    };

    /// Reads the head of the entry at the cursor and moves the cursor behind the entry.
    /// Null for the empty entry that ends a list.
    fn entry(t: *const Table, c: *Cursor) bytes.Error!?Entry {
        var length: u64 = try c.int(u32);
        const wide = length == 0xffffffff;
        if (wide) length = try c.int(u64) else if (length >= 0xfffffff0) return error.Malformed;
        if (length == 0) return null;
        const start = c.at;
        try c.skip(length);
        var e: Cursor = .{ .b = t.data[0..c.at], .at = start };
        // In .eh_frame the ID has 4 bytes, also in long entries (gcc and binutils agree).
        const id = if (t.flavor == .eh_frame) try e.int(u32) else try e.offset(wide);
        const cie: ?u64 = switch (t.flavor) {
            .eh_frame => if (id == 0) null else std.math.sub(u64, start, id) catch return error.Malformed,
            .debug_frame => if (id == (if (wide) @as(u64, std.math.maxInt(u64)) else std.math.maxInt(u32))) null else id,
        };
        return .{ .c = e, .cie = cie, .wide = wide };
    }

    fn cieAt(t: *const Table, at: u64) Error!Cie {
        var all = try Cursor.from(t.data, at);
        var e = try t.entry(&all) orelse return error.Malformed;
        if (e.cie != null) return error.Malformed;
        const c = &e.c;
        const version = try c.int(u8);
        if (version != 1 and version != 3 and version != 4) return error.Unsupported;
        const augmentation = try c.string();
        var cie: Cie = undefined;
        cie = .{ .code_align = 0, .data_align = 0, .return_column = 0, .code = "" };
        if (version == 4) {
            cie.address_size = try c.int(u8);
            if (cie.address_size != 8 and cie.address_size != 4) return error.Unsupported;
            if (try c.int(u8) != 0) return error.Unsupported; // segment selectors
        }
        cie.code_align = try c.uleb();
        cie.data_align = try c.sleb();
        cie.return_column = if (version == 1) try c.int(u8) else try c.uleb();
        if (cie.return_column >= column_count) return error.Unsupported;
        if (augmentation.len > 0) {
            // Without the length that 'z' announces, unknown data cannot be skipped.
            if (augmentation[0] != 'z' or augmentation.len > 16) return error.Unsupported;
            cie.augmented = true;
            const n = try c.uleb();
            var a: Cursor = .{ .b = try c.take(n) };
            for (augmentation[1..]) |x| switch (x) {
                'R' => cie.encoding = try a.int(u8),
                'S' => cie.signal = true,
                'L' => _ = try a.int(u8),
                'P' => {
                    const encoding = try a.int(u8);
                    // Aligned to the address, which matters for the bytes that follow it.
                    if (encoding & 0x70 == 0x50) return error.Unsupported;
                    _ = try pointer(&a, encoding & 0x0f, 0, 8);
                },
                'B', 'G' => {}, // AArch64: signed with key B; memory tagging
                else => return error.Unsupported,
            };
        }
        cie.code = c.b[c.at..];
        return cie;
    }

    /// The addresses an FDE covers. The cursor stops behind them.
    fn range(t: *const Table, c: *Cursor, cie: Cie) Error![2]u64 {
        if (cie.encoding & 0x80 != 0) return error.Unsupported; // through a pointer in memory
        const base: u64 = switch (cie.encoding & 0x70) {
            0x00 => 0,
            0x10 => t.addr +% c.at,
            else => return error.Unsupported,
        };
        const low = try pointer(c, cie.encoding & 0x0f, base, cie.address_size);
        const size = try pointer(c, cie.encoding & 0x07, 0, cie.address_size);
        return .{ low, std.math.add(u64, low, size) catch return error.Malformed };
    }

    fn find(t: *const Table, pc: u64) ?Fde {
        var i = std.sort.upperBound(Fde, t.fdes, pc, struct {
            fn order(a: u64, f: Fde) std.math.Order {
                return std.math.order(a, f.low);
            }
        }.order);
        while (i > 0) {
            i -= 1;
            const f = t.fdes[i];
            if (pc < f.high) return f;
            if (f.reach <= pc) return null;
        }
        return null;
    }

    /// The rules at an address, or null if no entry covers it.
    pub fn rowAt(t: *const Table, pc: u64) Error!?Row {
        const f = t.find(pc) orelse return null;
        var all = try Cursor.from(t.data, f.at);
        var e = try t.entry(&all) orelse return error.Malformed;
        const cie = try t.cieAt(e.cie orelse return error.Malformed);
        _ = try t.range(&e.c, cie);
        if (cie.augmented) try e.c.skip(try e.c.uleb());
        var p: Program = .{ .t = t, .cie = cie, .loc = f.low };
        p.row.return_column = @intCast(cie.return_column);
        p.row.signal = cie.signal;
        // The CIE's part holds from the start, whatever address it mentions.
        var first: Cursor = .{ .b = cie.code };
        try p.run(&first, std.math.maxInt(u64));
        p.initial = p.row;
        p.loc = f.low;
        try p.run(&e.c, pc);
        return p.row;
    }
};

fn pointer(c: *Cursor, format: u8, base: u64, address_size: u8) Error!u64 {
    return base +% switch (format) {
        0x00 => try c.sized(address_size),
        0x01 => try c.uleb(),
        0x02 => try c.int(u16),
        0x03 => try c.int(u32),
        0x04, 0x0c => try c.int(u64),
        0x09 => @as(u64, @bitCast(try c.sleb())),
        0x0a => @as(u64, @bitCast(@as(i64, try c.int(i16)))),
        0x0b => @as(u64, @bitCast(@as(i64, try c.int(i32)))),
        else => return error.Unsupported,
    };
}

/// Compilers nest this one or two deep.
const remember_max = 8;

const Program = struct {
    t: *const Table,
    cie: Cie,
    row: Row = .{},
    initial: Row = .{},
    loc: u64,
    stack: [remember_max]Row = undefined,
    depth: usize = 0,

    /// Carries out instructions up to the row that holds at `pc`.
    fn run(p: *Program, c: *Cursor, pc: u64) Error!void {
        while (c.left() > 0) {
            const op = try c.int(u8);
            const low: u64 = op & 0x3f;
            switch (op & 0xc0) {
                CFA.advance_loc => if (p.advance(low, pc)) return,
                CFA.offset => p.set(low, .{ .kind = .offset, .n = p.data(try c.uleb()) }),
                CFA.restore => p.restore(low),
                else => switch (op) {
                    CFA.nop => {},
                    CFA.set_loc => {
                        const base: u64 = if (p.cie.encoding & 0x70 == 0x10) p.t.addr +% c.at else 0;
                        const to = try pointer(c, p.cie.encoding & 0x0f, base, p.cie.address_size);
                        if (to > pc) return;
                        p.loc = to;
                    },
                    CFA.advance_loc1 => if (p.advance(try c.int(u8), pc)) return,
                    CFA.advance_loc2 => if (p.advance(try c.int(u16), pc)) return,
                    CFA.advance_loc4 => if (p.advance(try c.int(u32), pc)) return,
                    CFA.offset_extended => p.set(try c.uleb(), .{ .kind = .offset, .n = p.data(try c.uleb()) }),
                    CFA.offset_extended_sf => p.set(try c.uleb(), .{ .kind = .offset, .n = p.signedData(try c.sleb()) }),
                    CFA.GNU_negative_offset_extended => p.set(try c.uleb(), .{ .kind = .offset, .n = 0 -% p.data(try c.uleb()) }),
                    CFA.val_offset => p.set(try c.uleb(), .{ .kind = .val_offset, .n = p.data(try c.uleb()) }),
                    CFA.val_offset_sf => p.set(try c.uleb(), .{ .kind = .val_offset, .n = p.signedData(try c.sleb()) }),
                    CFA.restore_extended => p.restore(try c.uleb()),
                    CFA.undefined => p.set(try c.uleb(), .{ .kind = .undefined }),
                    CFA.same_value => p.set(try c.uleb(), .{ .kind = .same }),
                    CFA.register => p.set(try c.uleb(), .{ .kind = .register, .n = std.math.cast(i64, try c.uleb()) orelse return error.Malformed }),
                    CFA.expression => p.set(try c.uleb(), .{ .kind = .expression, .code = try c.take(try c.uleb()) }),
                    CFA.val_expression => p.set(try c.uleb(), .{ .kind = .val_expression, .code = try c.take(try c.uleb()) }),
                    CFA.remember_state => {
                        if (p.depth == remember_max) return error.Unsupported;
                        p.stack[p.depth] = p.row;
                        p.depth += 1;
                    },
                    CFA.restore_state => {
                        if (p.depth == 0) return error.Malformed;
                        p.depth -= 1;
                        // The CFA as well, as GCC and everyone after it do.
                        p.row = p.stack[p.depth];
                    },
                    CFA.def_cfa => p.cfa(try c.uleb(), @bitCast(try c.uleb())),
                    CFA.def_cfa_sf => p.cfa(try c.uleb(), p.signedData(try c.sleb())),
                    CFA.def_cfa_register => {
                        if (p.row.cfa.kind != .offset) return error.Malformed;
                        p.row.cfa_register = try c.uleb();
                    },
                    CFA.def_cfa_offset, CFA.def_cfa_offset_sf => {
                        if (p.row.cfa.kind != .offset) return error.Malformed;
                        p.row.cfa.n = if (op == CFA.def_cfa_offset) @bitCast(try c.uleb()) else p.signedData(try c.sleb());
                    },
                    CFA.def_cfa_expression => p.row.cfa = .{ .kind = .expression, .code = try c.take(try c.uleb()) },
                    CFA.GNU_args_size => _ = try c.uleb(),
                    // DW_CFA_AARCH64_negate_ra_state, which SPARC uses for its windows.
                    CFA.GNU_window_save => {
                        const s = &p.row.rules[sign_state];
                        s.* = .{ .kind = .val_offset, .n = if (s.kind == .val_offset and s.n == 1) 0 else 1 };
                    },
                    else => return error.Unsupported,
                },
            }
        }
    }

    /// True when the row before the advance is the one that holds at `pc`.
    fn advance(p: *Program, by: u64, pc: u64) bool {
        const to = p.loc +| by *| p.cie.code_align;
        if (to > pc) return true;
        p.loc = to;
        return false;
    }

    fn data(p: *const Program, n: u64) i64 {
        return @as(i64, @bitCast(n)) *% p.cie.data_align;
    }

    fn signedData(p: *const Program, n: i64) i64 {
        return n *% p.cie.data_align;
    }

    fn cfa(p: *Program, register: u64, offset: i64) void {
        p.row.cfa_register = register;
        p.row.cfa = .{ .kind = .offset, .n = offset };
    }

    fn set(p: *Program, register: u64, r: Rule) void {
        if (register < column_count) p.row.rules[@intCast(register)] = r;
    }

    fn restore(p: *Program, register: u64) void {
        if (register < column_count) p.row.rules[@intCast(register)] = p.initial.rules[@intCast(register)];
    }
};

/// Whether the return address carries a signature, which has to be removed.
pub fn returnSigned(r: *const Row) bool {
    const s = r.rules[sign_state];
    return s.kind == .val_offset and s.n & 1 == 1;
}
