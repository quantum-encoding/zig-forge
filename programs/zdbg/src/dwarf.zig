//! .debug_info, DWARF 2 to 5: compilation units, their entries, and which function, inlined
//! function and source line an address belongs to.
//!
//! Units are read when an address needs them. A damaged unit is left out and the rest stays
//! usable.

const std = @import("std");
const bytes = @import("bytes.zig");
const abbrev = @import("abbrev.zig");
const line = @import("line.zig");
const DW = std.dwarf;
const FORM = DW.FORM;
const TAG = DW.TAG;
const Allocator = std.mem.Allocator;
const Cursor = bytes.Cursor;
const none: u32 = std.math.maxInt(u32);

pub const At = abbrev.At;

pub const Sections = struct {
    info: []const u8 = "",
    abbrev: []const u8 = "",
    str: []const u8 = "",
    str_offsets: []const u8 = "",
    line: []const u8 = "",
    line_str: []const u8 = "",
    ranges: []const u8 = "",
    rnglists: []const u8 = "",
    loc: []const u8 = "",
    loclists: []const u8 = "",
    addr: []const u8 = "",
    types: []const u8 = "",
};

pub const Error = bytes.Error || Allocator.Error || error{
    /// A version, form or kind of unit that this library does not read.
    Unsupported,
    /// Tables that overlap so much that reading them would never end.
    TooMuchWork,
};

/// An attribute as it is encoded. Its unit says what it means.
pub const Value = struct {
    form: u16 = 0,
    n: u64 = 0,
    b: []const u8 = "",

    pub fn signed(v: Value) i64 {
        return switch (v.form) {
            FORM.data1 => @as(i8, @bitCast(@as(u8, @truncate(v.n)))),
            FORM.data2 => @as(i16, @bitCast(@as(u16, @truncate(v.n)))),
            FORM.data4 => @as(i32, @bitCast(@as(u32, @truncate(v.n)))),
            else => @bitCast(v.n),
        };
    }

    pub fn isAddress(v: Value) bool {
        return switch (v.form) {
            FORM.addr, FORM.addrx, FORM.addrx1, FORM.addrx2, FORM.addrx3, FORM.addrx4 => true,
            else => false,
        };
    }

    /// A number, and not an offset, an address or bytes.
    pub fn isConstant(v: Value) bool {
        return switch (v.form) {
            FORM.data1, FORM.data2, FORM.data4, FORM.data8, FORM.sdata, FORM.udata, FORM.implicit_const => true,
            else => false,
        };
    }

    /// DWARF expressions, which were plain blocks before version 4.
    pub fn isBlock(v: Value) bool {
        return switch (v.form) {
            FORM.exprloc, FORM.block, FORM.block1, FORM.block2, FORM.block4 => true,
            else => false,
        };
    }
};

/// A debugging information entry: its tag and the attributes that this library knows.
pub const Entry = struct {
    /// In .debug_info.
    at: u64 = 0,
    tag: u16 = 0,
    children: bool = false,
    has: std.EnumSet(At) = .{},
    values: std.EnumArray(At, Value) = undefined,

    pub fn get(e: *const Entry, at: At) ?Value {
        return if (e.has.contains(at)) e.values.get(at) else null;
    }

    pub fn number(e: *const Entry, at: At) ?u64 {
        const v = e.get(at) orelse return null;
        return v.n;
    }
};

pub const Range = struct { low: u64, high: u64 };

pub const Name = struct {
    /// As in the source.
    name: []const u8 = "",
    /// As the linker knows it, when that differs.
    linkage: []const u8 = "",
    decl_file: ?line.Path = null,
    decl_line: u32 = 0,

    pub fn best(n: Name) []const u8 {
        return if (n.linkage.len != 0) n.linkage else n.name;
    }
};

/// A function, an inlined call or a block, at its place in the tree.
pub const Scope = struct {
    entry: u64,
    /// Index of the first scope that is not inside this one.
    end: u32,
    parent: u32,
    ranges: u32,
    range_count: u32,
    call_file: u32,
    call_line: u32,
    call_discriminator: u32,
    call_column: u16,
    kind: enum(u8) { function, inlined, block },
};

pub const Scopes = struct {
    list: []const Scope = &.{},
    ranges: []const Range = &.{},
    /// The functions with code, by address.
    functions: []const Function = &.{},

    /// `reach` is the highest end among the functions up to this one.
    const Function = struct { low: u64, high: u64, reach: u64, scope: u32 };

    fn holds(s: *const Scopes, i: u32, pc: u64) bool {
        const x = s.list[i];
        for (s.ranges[x.ranges..][0..x.range_count]) |r| if (pc >= r.low and pc < r.high) return true;
        return false;
    }

    /// The function that starts last before `pc` among those that hold it.
    fn find(s: *const Scopes, pc: u64) ?u32 {
        var i = std.sort.upperBound(Function, s.functions, pc, struct {
            fn order(a: u64, f: Function) std.math.Order {
                return std.math.order(a, f.low);
            }
        }.order);
        while (i > 0) {
            i -= 1;
            const f = s.functions[i];
            if (pc < f.high) return f.scope;
            if (f.reach <= pc) return null;
        }
        return null;
    }
};

pub const Unit = struct {
    /// Of the header in .debug_info, and of the byte after the unit.
    start: u64,
    end: u64,
    /// The first entry.
    root: u64,
    abbrev_offset: u64,
    version: u16,
    wide: bool,
    address_size: u8,
    type: u8,
    /// A type unit's.
    signature: u64 = 0,
    type_entry: u64 = 0,

    state: enum { new, ready, bad } = .new,
    abbrevs: *const abbrev.Table = undefined,
    name: []const u8 = "",
    comp_dir: []const u8 = "",
    language: u64 = 0,
    line_offset: ?u64 = null,
    low_pc: u64 = 0,
    str_offsets_base: u64 = 0,
    addr_base: u64 = 0,
    rnglists_base: u64 = 0,
    loclists_base: u64 = 0,
    scopes: ?Scopes = null,
    scopes_bad: bool = false,
    lines: ?*const line.Table = null,
    lines_bad: bool = false,
};

/// Where code comes from. An address has several when functions were inlined.
pub const Location = struct {
    function: ?Name,
    file: ?line.Path,
    line: u32,
    column: u16,
    discriminator: u32 = 0,
    /// The code belongs to the next location of the list, into which it was inlined.
    inlined: bool,
};

const UnitRange = struct { low: u64, high: u64, reach: u64, unit: u32 };

/// References from entry to entry, such as from a call to its function.
const hops_max = 16;

pub const Dwarf = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    s: Sections,
    code_start: u64,
    units: []Unit,
    by_address: ?[]const UnitRange = null,
    tables: std.AutoHashMapUnmanaged(u64, *const abbrev.Table) = .empty,
    line_tables: std.AutoHashMapUnmanaged(u64, *const line.Table) = .empty,
    /// Bytes of tables that may still be read. Every table is read once, so a file whose
    /// tables do not overlap needs no more than its size.
    work: u64,
    definitions: ?std.StringHashMapUnmanaged(u64) = null,

    /// The sections must outlive the result. Code below `code_start` is taken for functions
    /// that the linker dropped: `Image.codeStart`.
    pub fn init(gpa: Allocator, s: Sections, code_start: u64) Error!Dwarf {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var units: std.ArrayList(Unit) = .empty;
        var c: Cursor = .{ .b = s.info };
        while (c.left() > 0) {
            // Without the length there is no way to the next unit.
            const u = unitHeader(&c, s.abbrev.len) catch |e| switch (e) {
                error.Unsupported => continue,
                else => break,
            };
            try units.append(arena.allocator(), u);
            if (units.items.len >= none) return error.Unsupported;
        }
        var size: u64 = 0;
        inline for (@typeInfo(Sections).@"struct".field_names) |f| size += @field(s, f).len;
        return .{ .gpa = gpa, .arena = arena, .s = s, .code_start = code_start, .units = units.items, .work = 4 * size + (1 << 20) };
    }

    pub fn deinit(d: *Dwarf) void {
        d.arena.deinit();
        d.* = undefined;
    }

    /// Leaves the cursor behind the unit, also when it is not supported.
    fn unitHeader(c: *Cursor, abbrev_len: usize) Error!Unit {
        var u: Unit = undefined;
        u = .{ .start = c.at, .end = 0, .root = 0, .abbrev_offset = 0, .version = 0, .wide = false, .address_size = 0, .type = DW.UT.compile };
        var length: u64 = try c.int(u32);
        if (length == 0xffffffff) {
            u.wide = true;
            length = try c.int(u64);
        } else if (length >= 0xfffffff0) return error.Malformed;
        const at = c.at;
        try c.skip(length);
        u.end = c.at;
        var h: Cursor = .{ .b = c.b[0..c.at], .at = at };
        return unitFields(&h, &u, abbrev_len) catch error.Unsupported;
    }

    fn unitFields(h: *Cursor, u: *Unit, abbrev_len: usize) Error!Unit {
        u.version = try h.int(u16);
        if (u.version < 2 or u.version > 5) return error.Unsupported;
        if (u.version == 5) {
            u.type = try h.int(u8);
            u.address_size = try h.int(u8);
            u.abbrev_offset = try h.offset(u.wide);
            switch (u.type) {
                DW.UT.compile, DW.UT.partial => {},
                DW.UT.skeleton, DW.UT.split_compile => try h.skip(8),
                DW.UT.type, DW.UT.split_type => {
                    u.signature = try h.int(u64);
                    u.type_entry = u.start +| try h.offset(u.wide);
                },
                else => return error.Unsupported,
            }
        } else {
            u.abbrev_offset = try h.offset(u.wide);
            u.address_size = try h.int(u8);
        }
        if (u.address_size != 8 and u.address_size != 4) return error.Unsupported;
        if (u.abbrev_offset >= abbrev_len) return error.Malformed;
        u.root = h.at;
        return u.*;
    }

    /// The entry of a structure, union or class with its members, by name. The first search
    /// looks through all units, the others in what that found.
    pub fn definition(d: *Dwarf, name: []const u8) Error!?u64 {
        if (d.definitions == null) {
            var all: std.StringHashMapUnmanaged(u64) = .empty;
            const arena = d.arena.allocator();
            for (d.units) |*u| d.define(u, arena, &all) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
            d.definitions = all;
        }
        return d.definitions.?.get(name);
    }

    fn define(d: *Dwarf, u: *Unit, arena: Allocator, all: *std.StringHashMapUnmanaged(u64)) Error!void {
        var w = try d.walk(u, u.root);
        var e: Entry = .{};
        var depth: usize = 0;
        while (true) switch (try w.next(&e)) {
            .end => return,
            .up => {
                depth -|= 1;
                if (depth == 0) return;
            },
            .entry => {
                switch (e.tag) {
                    DW.TAG.structure_type, DW.TAG.class_type, DW.TAG.union_type => if (depth == 1 and e.get(.declaration) == null) if (e.get(.name)) |v| if (d.string(u, v)) |name| {
                        const x = try all.getOrPut(arena, name);
                        if (!x.found_existing) x.value_ptr.* = e.at;
                    },
                    else => {},
                }
                if (e.children) depth += 1;
                if (depth == 0) return;
            },
        };
    }

    fn charge(d: *Dwarf, n: u64) Error!void {
        if (n > d.work) return error.TooMuchWork;
        d.work -= n;
    }

    /// Reads what the other functions need of a unit.
    pub fn prepare(d: *Dwarf, u: *Unit) Error!void {
        switch (u.state) {
            .ready => return,
            .bad => return error.Malformed,
            .new => {},
        }
        d.readRoot(u) catch |e| {
            if (e != error.OutOfMemory) u.state = .bad;
            return e;
        };
        u.state = .ready;
    }

    fn readRoot(d: *Dwarf, u: *Unit) Error!void {
        const slot = try d.tables.getOrPut(d.arena.allocator(), u.abbrev_offset);
        if (!slot.found_existing) {
            errdefer d.tables.removeByPtr(slot.key_ptr);
            var c = try Cursor.from(d.s.abbrev, u.abbrev_offset);
            const t = try d.arena.allocator().create(abbrev.Table);
            // Failed attempts count as well: they read just as much.
            const before = c.at;
            t.* = abbrev.parse(d.arena.allocator(), &c) catch |e| {
                try d.charge(c.at - before);
                return e;
            };
            try d.charge(c.at - before);
            slot.value_ptr.* = t;
        }
        u.abbrevs = slot.value_ptr.*;

        var e: Entry = .{};
        var c: Cursor = .{ .b = d.s.info[0..@intCast(u.end)], .at = @intCast(u.root) };
        if (!try readEntry(u, &c, &e)) return error.Malformed;
        switch (e.tag) {
            TAG.compile_unit, TAG.partial_unit, TAG.type_unit, TAG.skeleton_unit => {},
            else => return error.Malformed,
        }
        // The bases come first: the strings and addresses need them.
        u.str_offsets_base = e.number(.str_offsets_base) orelse 0;
        u.addr_base = e.number(.addr_base) orelse 0;
        u.rnglists_base = e.number(.rnglists_base) orelse 0;
        u.loclists_base = e.number(.loclists_base) orelse 0;
        u.language = e.number(.language) orelse 0;
        u.line_offset = e.number(.stmt_list);
        if (e.get(.name)) |v| u.name = d.string(u, v) orelse "";
        if (e.get(.comp_dir)) |v| u.comp_dir = d.string(u, v) orelse "";
        if (e.get(.low_pc)) |v| u.low_pc = d.address(u, v) orelse 0;
    }

    pub fn string(d: *const Dwarf, u: *const Unit, v: Value) ?[]const u8 {
        return switch (v.form) {
            FORM.string => v.b,
            FORM.strp => bytes.stringAt(d.s.str, v.n),
            FORM.line_strp => bytes.stringAt(d.s.line_str, v.n),
            FORM.strx, FORM.strx1, FORM.strx2, FORM.strx3, FORM.strx4 => {
                const off = indexed(d.s.str_offsets, u.str_offsets_base, v.n, if (u.wide) 8 else 4) orelse return null;
                return bytes.stringAt(d.s.str, off);
            },
            else => null,
        };
    }

    pub fn address(d: *const Dwarf, u: *const Unit, v: Value) ?u64 {
        if (v.form == FORM.addr) return v.n;
        if (!v.isAddress()) return null;
        return d.indexedAddress(u, v.n);
    }

    pub fn indexedAddress(d: *const Dwarf, u: *const Unit, index: u64) ?u64 {
        return indexed(d.s.addr, u.addr_base, index, u.address_size);
    }

    fn indexed(table: []const u8, base: u64, index: u64, size: u8) ?u64 {
        const at = std.math.add(u64, base, std.math.mul(u64, index, size) catch return null) catch return null;
        var c = Cursor.from(table, at) catch return null;
        return c.sized(size) catch null;
    }

    /// The entry another one refers to.
    pub fn reference(d: *const Dwarf, u: *const Unit, v: Value) ?u64 {
        return switch (v.form) {
            FORM.ref1, FORM.ref2, FORM.ref4, FORM.ref8, FORM.ref_udata => std.math.add(u64, u.start, v.n) catch null,
            FORM.ref_addr => v.n,
            FORM.ref_sig8 => for (d.units) |*t| {
                if ((t.type == DW.UT.type or t.type == DW.UT.split_type) and t.signature == v.n) break t.type_entry;
            } else null,
            else => null, // into a supplementary file
        };
    }

    /// The unit an entry lies in.
    pub fn unitOf(d: *const Dwarf, entry: u64) ?*Unit {
        const i = std.sort.upperBound(Unit, d.units, entry, struct {
            fn order(a: u64, u: Unit) std.math.Order {
                return std.math.order(a, u.start);
            }
        }.order);
        if (i == 0) return null;
        const u = &d.units[i - 1];
        return if (entry >= u.root and entry < u.end) u else null;
    }

    /// Reads the entry at an offset of .debug_info, and says which unit it belongs to.
    pub fn entryAt(d: *Dwarf, at: u64, e: *Entry) Error!*Unit {
        const u = d.unitOf(at) orelse return error.Malformed;
        try d.prepare(u);
        var c: Cursor = .{ .b = d.s.info[0..@intCast(u.end)], .at = @intCast(at) };
        if (!try readEntry(u, &c, e)) return error.Malformed;
        return u;
    }

    /// Walks the entries of a unit in the order of the file, from `at` on.
    pub fn walk(d: *Dwarf, u: *Unit, at: u64) Error!Walker {
        try d.prepare(u);
        return .{ .u = u, .c = try Cursor.from(d.s.info[0..@intCast(u.end)], at) };
    }

    /// The addresses an entry covers, without empty ones and those of dropped functions.
    pub fn ranges(d: *Dwarf, u: *const Unit, e: *const Entry, gpa: Allocator, out: *std.ArrayList(Range)) Error!void {
        if (e.get(.ranges)) |v| {
            const offset = if (v.form == FORM.rnglistx) o: {
                const size: u8 = if (u.wide) 8 else 4;
                break :o std.math.add(u64, u.rnglists_base, indexed(d.s.rnglists, u.rnglists_base, v.n, size) orelse return error.Malformed) catch return error.Malformed;
            } else v.n;
            if (u.version >= 5) return d.rangeList(u, offset, gpa, out);
            return d.oldRangeList(u, offset, gpa, out);
        }
        const low = d.address(u, e.get(.low_pc) orelse return) orelse return error.Malformed;
        const v = e.get(.high_pc) orelse return;
        const high = if (v.isAddress()) d.address(u, v) orelse return error.Malformed else low +| v.n;
        try d.addRange(gpa, out, low, high);
    }

    fn addRange(d: *const Dwarf, gpa: Allocator, out: *std.ArrayList(Range), low: u64, high: u64) Allocator.Error!void {
        if (high <= low or low < d.code_start) return;
        try out.append(gpa, .{ .low = low, .high = high });
    }

    fn oldRangeList(d: *Dwarf, u: *const Unit, offset: u64, gpa: Allocator, out: *std.ArrayList(Range)) Error!void {
        var c = try Cursor.from(d.s.ranges, offset);
        const highest: u64 = if (u.address_size == 8) std.math.maxInt(u64) else std.math.maxInt(u32);
        var base = u.low_pc;
        while (true) {
            try d.charge(2 * @as(u64, u.address_size));
            const low = try c.sized(u.address_size);
            const high = try c.sized(u.address_size);
            if (low == highest) {
                base = high;
                continue;
            }
            if (low == 0 and high == 0) return;
            try d.addRange(gpa, out, base +| low, base +| high);
        }
    }

    fn rangeList(d: *Dwarf, u: *const Unit, offset: u64, gpa: Allocator, out: *std.ArrayList(Range)) Error!void {
        var c = try Cursor.from(d.s.rnglists, offset);
        var base = u.low_pc;
        while (true) {
            const before = c.at;
            var low: u64 = 0;
            var high: u64 = 0;
            switch (try c.int(u8)) {
                0 => return, // DW_RLE_end_of_list
                1 => base = d.indexedAddress(u, try c.uleb()) orelse return error.Malformed, // base_addressx
                2 => { // startx_endx
                    low = d.indexedAddress(u, try c.uleb()) orelse return error.Malformed;
                    high = d.indexedAddress(u, try c.uleb()) orelse return error.Malformed;
                },
                3 => { // startx_length
                    low = d.indexedAddress(u, try c.uleb()) orelse return error.Malformed;
                    high = low +| try c.uleb();
                },
                4 => { // offset_pair
                    low = base +| try c.uleb();
                    high = base +| try c.uleb();
                },
                5 => base = try c.sized(u.address_size), // base_address
                6 => { // start_end
                    low = try c.sized(u.address_size);
                    high = try c.sized(u.address_size);
                },
                7 => { // start_length
                    low = try c.sized(u.address_size);
                    high = low +| try c.uleb();
                },
                else => return error.Malformed,
            }
            try d.charge(c.at - before);
            try d.addRange(gpa, out, low, high);
        }
    }

    fn unitRanges(d: *Dwarf) Error![]const UnitRange {
        if (d.by_address) |r| return r;
        var list: std.ArrayList(UnitRange) = .empty;
        var found: std.ArrayList(Range) = .empty;
        defer found.deinit(d.gpa);
        for (d.units, 0..) |*u, i| {
            found.clearRetainingCapacity();
            d.oneUnitRanges(u, &found) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
            for (found.items) |r| try list.append(d.arena.allocator(), .{ .low = r.low, .high = r.high, .reach = 0, .unit = @intCast(i) });
        }
        std.mem.sort(UnitRange, list.items, {}, struct {
            fn before(_: void, a: UnitRange, b: UnitRange) bool {
                return a.low < b.low;
            }
        }.before);
        var reach: u64 = 0;
        for (list.items) |*r| {
            reach = @max(reach, r.high);
            r.reach = reach;
        }
        d.by_address = list.items;
        return list.items;
    }

    fn oneUnitRanges(d: *Dwarf, u: *Unit, out: *std.ArrayList(Range)) Error!void {
        if (u.type == DW.UT.type or u.type == DW.UT.split_type) return;
        var e: Entry = .{};
        _ = try d.entryAt(u.root, &e);
        try d.ranges(u, &e, d.gpa, out);
        // Not every producer says what a unit covers.
        if (e.get(.ranges) == null and e.get(.high_pc) == null and e.children) {
            const s = try d.scopesOf(u);
            for (s.functions) |f| try out.append(d.gpa, .{ .low = f.low, .high = f.high });
        }
    }

    /// The compilation unit that code comes from.
    pub fn unitAt(d: *Dwarf, pc: u64) Error!?*Unit {
        const list = try d.unitRanges();
        var i = std.sort.upperBound(UnitRange, list, pc, struct {
            fn order(a: u64, r: UnitRange) std.math.Order {
                return std.math.order(a, r.low);
            }
        }.order);
        while (i > 0) {
            i -= 1;
            if (pc < list[i].high) return &d.units[list[i].unit];
            if (list[i].reach <= pc) return null;
        }
        return null;
    }

    pub fn linesOf(d: *Dwarf, u: *Unit) Error!?*const line.Table {
        if (u.lines) |t| return t;
        if (u.lines_bad) return error.Malformed;
        try d.prepare(u);
        const offset = u.line_offset orelse return null;
        // Units may share a table.
        if (d.line_tables.get(offset)) |t| {
            u.lines = t;
            return t;
        }
        const t = d.readLines(u, offset) catch |e| {
            if (e != error.OutOfMemory) u.lines_bad = true;
            return e;
        };
        u.lines = t;
        return t;
    }

    fn readLines(d: *Dwarf, u: *const Unit, offset: u64) Error!*const line.Table {
        const arena = d.arena.allocator();
        // Of a damaged table it is unknown how much was read: its announced size at most.
        var c = try Cursor.from(d.s.line, offset);
        const length = try c.int(u32);
        try d.charge(@min(c.left(), if (length == 0xffffffff) try c.int(u64) else length));
        const t = try arena.create(line.Table);
        t.* = try line.parse(arena, d.gpa, d.s.line, offset, u.address_size, .{ .str = d.s.str, .line_str = d.s.line_str }, d.code_start);
        try d.line_tables.put(arena, offset, t);
        return t;
    }

    /// All functions, inlined calls and blocks of a unit.
    pub fn scopesOf(d: *Dwarf, u: *Unit) Error!*const Scopes {
        if (u.scopes) |*s| return s;
        if (u.scopes_bad) return error.Malformed;
        u.scopes = d.readScopes(u) catch |e| {
            if (e != error.OutOfMemory) u.scopes_bad = true;
            return e;
        };
        return &u.scopes.?;
    }

    fn readScopes(d: *Dwarf, u: *Unit) Error!Scopes {
        const gpa = d.gpa;
        var list: std.ArrayList(Scope) = .empty;
        defer list.deinit(gpa);
        var found: std.ArrayList(Range) = .empty;
        defer found.deinit(gpa);
        var functions: std.ArrayList(Scopes.Function) = .empty;
        defer functions.deinit(gpa);
        // The scope that each level of entries lies in.
        var parents: std.ArrayList(u32) = .empty;
        defer parents.deinit(gpa);
        var at = none; // the scope that surrounds the current entry

        var w = try d.walk(u, u.root);
        var e: Entry = .{};
        while (true) {
            const step = w.next(&e) catch |err| switch (err) {
                // What came before the damage is good.
                error.Truncated, error.Malformed, error.Unsupported => break,
                else => |x| return x,
            };
            switch (step) {
                .end => break,
                .up => {
                    const outer = parents.pop() orelse break;
                    while (at != outer and at != none) {
                        list.items[at].end = @intCast(list.items.len);
                        at = list.items[at].parent;
                    }
                },
                .entry => {
                    if (e.children) try parents.append(gpa, at);
                    const kind: @FieldType(Scope, "kind") = switch (e.tag) {
                        TAG.subprogram, TAG.entry_point => .function,
                        TAG.inlined_subroutine => .inlined,
                        TAG.lexical_block => .block,
                        else => continue,
                    };
                    const first = found.items.len;
                    d.ranges(u, &e, gpa, &found) catch |err| switch (err) {
                        error.OutOfMemory, error.TooMuchWork => |x| return x,
                        else => {},
                    };
                    const count = found.items.len - first;
                    if (list.items.len >= none or found.items.len >= none) return error.Unsupported;
                    const i: u32 = @intCast(list.items.len);
                    try list.append(gpa, .{
                        .entry = e.at,
                        .end = i + 1,
                        .parent = at,
                        .ranges = @intCast(first),
                        .range_count = @intCast(count),
                        .call_file = std.math.lossyCast(u32, e.number(.call_file) orelse 0),
                        .call_line = std.math.lossyCast(u32, e.number(.call_line) orelse 0),
                        .call_discriminator = std.math.lossyCast(u32, e.number(.call_discriminator) orelse 0),
                        .call_column = std.math.lossyCast(u16, e.number(.call_column) orelse 0),
                        .kind = kind,
                    });
                    if (kind == .function) for (found.items[first..]) |r| {
                        try functions.append(gpa, .{ .low = r.low, .high = r.high, .reach = 0, .scope = i });
                    };
                    if (e.children) at = i;
                },
            }
        }
        while (at != none) : (at = list.items[at].parent) list.items[at].end = @intCast(list.items.len);

        std.mem.sort(Scopes.Function, functions.items, {}, struct {
            fn before(_: void, a: Scopes.Function, b: Scopes.Function) bool {
                return a.low < b.low;
            }
        }.before);
        var reach: u64 = 0;
        for (functions.items) |*f| {
            reach = @max(reach, f.high);
            f.reach = reach;
        }
        const arena = d.arena.allocator();
        return .{
            .list = try arena.dupe(Scope, list.items),
            .ranges = try arena.dupe(Range, found.items),
            .functions = try arena.dupe(Scopes.Function, functions.items),
        };
    }

    /// The function and the blocks and inlined calls inside it that hold `pc`, outermost first.
    pub fn scopesAt(d: *Dwarf, u: *Unit, pc: u64, gpa: Allocator, out: *std.ArrayList(Scope)) Error!void {
        const s = try d.scopesOf(u);
        const top = s.find(pc) orelse return;
        try out.append(gpa, s.list[top]);
        var i = top + 1;
        var end = s.list[top].end;
        while (i < end) {
            const x = s.list[i];
            // Some producers leave out what a block covers.
            if (x.kind == .block and x.range_count == 0) {
                i += 1;
                continue;
            }
            // A function inside another has its own place in the list of functions.
            if (x.kind != .function and s.holds(i, pc)) {
                try out.append(gpa, x);
                end = x.end;
                i += 1;
            } else i = x.end;
        }
    }

    /// The name of a function, which can be at the declaration or the function that the entry
    /// was made from.
    pub fn nameOf(d: *Dwarf, entry: u64) Error!Name {
        var n: Name = .{};
        var at = entry;
        var e: Entry = .{};
        for (0..hops_max) |_| {
            const u = try d.entryAt(at, &e);
            if (n.name.len == 0) if (e.get(.name)) |v| {
                n.name = d.string(u, v) orelse "";
            };
            if (n.linkage.len == 0) if (e.get(.linkage_name)) |v| {
                n.linkage = d.string(u, v) orelse "";
            };
            if (n.decl_line == 0) if (e.number(.decl_line)) |l| {
                n.decl_line = std.math.lossyCast(u32, l);
            };
            if (n.decl_file == null) if (e.number(.decl_file)) |f| {
                if (d.linesOf(u)) |t| {
                    if (t) |x| n.decl_file = x.path(f, u.comp_dir);
                } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            };
            const next = e.get(.abstract_origin) orelse e.get(.specification) orelse break;
            at = d.reference(u, next) orelse break;
        }
        return n;
    }

    /// Where the code at `pc` comes from: the innermost inlined function first, the function
    /// that has the code last. Nothing is added when the address is unknown. Names and paths
    /// live as long as the `Dwarf`.
    pub fn locate(d: *Dwarf, pc: u64, gpa: Allocator, out: *std.ArrayList(Location)) Error!void {
        const u = try d.unitAt(pc) orelse return;
        const table: ?*const line.Table = d.linesOf(u) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        var scopes: std.ArrayList(Scope) = .empty;
        defer scopes.deinit(gpa);
        d.scopesAt(u, pc, gpa, &scopes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };

        var next: Location = .{ .function = null, .file = null, .line = 0, .column = 0, .inlined = false };
        if (table) |t| if (t.find(pc)) |r| {
            next.file = t.path(r.file, u.comp_dir);
            next.line = r.line;
            next.column = r.column;
            next.discriminator = r.discriminator;
        };
        var i = scopes.items.len;
        while (i > 0) {
            i -= 1;
            const s = scopes.items[i];
            if (s.kind == .block) continue;
            next.function = d.nameOf(s.entry) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            next.inlined = s.kind == .inlined;
            try out.append(gpa, next);
            if (s.kind == .function) return;
            next = .{
                .function = null,
                .file = if (table) |t| t.path(s.call_file, u.comp_dir) else null,
                .line = s.call_line,
                .column = s.call_column,
                .discriminator = s.call_discriminator,
                .inlined = false,
            };
        }
        if (next.file != null or next.line != 0) try out.append(gpa, next);
    }
};

pub const Walker = struct {
    u: *const Unit,
    c: Cursor,

    pub const Step = enum {
        entry,
        /// The children of an entry end.
        up,
        /// The unit ends.
        end,
    };

    pub fn next(w: *Walker, e: *Entry) Error!Step {
        if (w.c.left() == 0) return .end;
        return if (try readEntry(w.u, &w.c, e)) .entry else .up;
    }
};

/// False for the null entry that ends a list of children.
fn readEntry(u: *const Unit, c: *Cursor, e: *Entry) Error!bool {
    e.at = c.at;
    e.has = .{};
    const code = try c.uleb();
    if (code == 0) return false;
    const a = u.abbrevs.get(code) orelse return error.Malformed;
    e.tag = a.tag;
    e.children = a.children;
    for (a.attrs) |x| {
        const v = try readValue(u, c, x);
        if (x.at == .other or e.has.contains(x.at)) continue;
        e.has.insert(x.at);
        e.values.set(x.at, v);
    }
    return true;
}

fn readValue(u: *const Unit, c: *Cursor, a: abbrev.Attr) Error!Value {
    var form = a.form;
    // Each turn takes a byte.
    while (form == FORM.indirect) form = std.math.cast(u16, try c.uleb()) orelse return error.Malformed;
    var v: Value = .{ .form = form };
    switch (form) {
        FORM.addr => v.n = try c.sized(u.address_size),
        FORM.data1, FORM.ref1, FORM.flag, FORM.strx1, FORM.addrx1 => v.n = try c.int(u8),
        FORM.data2, FORM.ref2, FORM.strx2, FORM.addrx2 => v.n = try c.int(u16),
        FORM.strx3, FORM.addrx3 => v.n = try c.int(u24),
        FORM.data4, FORM.ref4, FORM.strx4, FORM.addrx4, FORM.ref_sup4 => v.n = try c.int(u32),
        FORM.data8, FORM.ref8, FORM.ref_sig8, FORM.ref_sup8 => v.n = try c.int(u64),
        FORM.data16 => v.b = try c.take(16),
        FORM.udata, FORM.ref_udata, FORM.strx, FORM.addrx, FORM.loclistx, FORM.rnglistx => v.n = try c.uleb(),
        FORM.sdata => v.n = @bitCast(try c.sleb()),
        FORM.implicit_const => v.n = @bitCast(a.value),
        FORM.flag_present => v.n = 1,
        FORM.string => v.b = try c.string(),
        FORM.strp, FORM.line_strp, FORM.sec_offset, FORM.strp_sup, FORM.GNU_ref_alt, FORM.GNU_strp_alt => v.n = try c.offset(u.wide),
        // In version 2 a reference had the size of an address.
        FORM.ref_addr => v.n = if (u.version == 2) try c.sized(u.address_size) else try c.offset(u.wide),
        FORM.exprloc, FORM.block => v.b = try c.take(try c.uleb()),
        FORM.block1 => v.b = try c.take(try c.int(u8)),
        FORM.block2 => v.b = try c.take(try c.int(u16)),
        FORM.block4 => v.b = try c.take(try c.int(u32)),
        else => return error.Unsupported,
    }
    return v;
}
