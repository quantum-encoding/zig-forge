//! .debug_line: the program that says which source line each address comes from,
//! DWARF 2 to 5.

const std = @import("std");
const bytes = @import("bytes.zig");
const DW = std.dwarf;
const Cursor = bytes.Cursor;
const Allocator = std.mem.Allocator;

pub const Row = struct {
    addr: u64,
    line: u32,
    file: u32,
    discriminator: u32,
    column: u16,
    flags: Flags,

    pub const Flags = packed struct(u8) {
        /// A good place for a breakpoint.
        is_stmt: bool = false,
        basic_block: bool = false,
        end_sequence: bool = false,
        prologue_end: bool = false,
        epilogue_begin: bool = false,
        _: u3 = 0,
    };
};

/// Code without a gap. Its last row marks the end and belongs to no line.
pub const Sequence = struct { low: u64, high: u64, first: u32, count: u32 };

pub const File = struct { name: []const u8, dir: u64 };

/// The parts of a source file's path, each relative to the one before.
pub const Path = struct {
    comp_dir: []const u8 = "",
    dir: []const u8 = "",
    name: []const u8 = "",

    pub fn format(p: Path, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (absolute(p.name)) return w.writeAll(p.name);
        if (!absolute(p.dir)) try component(w, p.comp_dir);
        try component(w, p.dir);
        try w.writeAll(p.name);
    }

    fn component(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
        if (s.len == 0) return;
        try w.writeAll(s);
        if (s[s.len - 1] != '/') try w.writeByte('/');
    }

    fn absolute(s: []const u8) bool {
        return s.len > 0 and s[0] == '/';
    }
};

pub const Strings = struct { str: []const u8, line_str: []const u8 };

pub const Table = struct {
    version: u16,
    dirs: []const []const u8,
    files: []const File,
    rows: []const Row,
    /// Sorted by address.
    sequences: []const Sequence,
    /// How many bytes of the section it took.
    size: usize,

    /// The row an address belongs to.
    pub fn find(t: *const Table, addr: u64) ?*const Row {
        var i = std.sort.upperBound(Sequence, t.sequences, addr, struct {
            fn order(a: u64, s: Sequence) std.math.Order {
                return std.math.order(a, s.low);
            }
        }.order);
        while (i > 0) {
            i -= 1;
            const s = t.sequences[i];
            if (addr >= s.high) continue;
            const rows = t.rows[s.first..][0..s.count];
            const n = std.sort.upperBound(Row, rows, addr, struct {
                fn order(a: u64, r: Row) std.math.Order {
                    return std.math.order(a, r.addr);
                }
            }.order);
            // Between its first row and its end there always is one.
            return &rows[n - 1];
        }
        return null;
    }

    /// Of several rows for one address `find` has the last one. This prefers one where a
    /// statement begins, which is where a debugger says it is.
    pub fn statement(t: *const Table, addr: u64) ?*const Row {
        const last = t.find(addr) orelse return null;
        var i = last - t.rows.ptr;
        while (true) : (i -= 1) {
            const r = &t.rows[i];
            if (r.addr != last.addr or r.flags.end_sequence) return last;
            if (r.flags.is_stmt) return r;
            if (i == 0) return last;
        }
    }

    pub fn path(t: *const Table, file: u64, comp_dir: []const u8) ?Path {
        // DWARF 5 counts files from 0, the versions before from 1.
        const i = if (t.version >= 5) file else file -% 1;
        if (i >= t.files.len) return null;
        const f = t.files[@intCast(i)];
        // Directory 0 is the compilation's own in all versions; before 5 it is not listed.
        const d = if (t.version >= 5) f.dir else f.dir -% 1;
        return .{ .comp_dir = comp_dir, .dir = if (d < t.dirs.len) t.dirs[@intCast(d)] else "", .name = f.name };
    }
};

pub const Error = bytes.Error || Allocator.Error || error{Unsupported};

const Entry = struct { type: u64, form: u64 };

fn entryFormat(arena: Allocator, c: *Cursor) Error![]const Entry {
    const list = try arena.alloc(Entry, try c.int(u8));
    for (list) |*e| e.* = .{ .type = try c.uleb(), .form = try c.uleb() };
    return list;
}

const EntryReader = struct {
    c: *Cursor,
    wide: bool,
    strings: Strings,

    fn read(r: EntryReader, format: []const Entry) Error!File {
        var f: File = .{ .name = "", .dir = 0 };
        for (format) |e| {
            var text: ?[]const u8 = null;
            var number: u64 = 0;
            switch (e.form) {
                DW.FORM.string => text = try r.c.string(),
                DW.FORM.strp => text = bytes.stringAt(r.strings.str, try r.c.offset(r.wide)) orelse return error.Malformed,
                DW.FORM.line_strp => text = bytes.stringAt(r.strings.line_str, try r.c.offset(r.wide)) orelse return error.Malformed,
                DW.FORM.udata => number = try r.c.uleb(),
                DW.FORM.data1 => number = try r.c.int(u8),
                DW.FORM.data2 => number = try r.c.int(u16),
                DW.FORM.data4 => number = try r.c.int(u32),
                DW.FORM.data8 => number = try r.c.int(u64),
                DW.FORM.data16 => try r.c.skip(16),
                DW.FORM.block => try r.c.skip(try r.c.uleb()),
                else => return error.Unsupported,
            }
            switch (e.type) {
                1 => f.name = text orelse return error.Malformed, // DW_LNCT_path
                2 => f.dir = number, // DW_LNCT_directory_index
                else => {},
            }
        }
        return f;
    }
};

/// Reads the table at `offset`. Rows below `code_start` belong to functions that the linker
/// dropped.
pub fn parse(arena: Allocator, scratch: Allocator, section: []const u8, offset: u64, address_size: u8, strings: Strings, code_start: u64) Error!Table {
    var all = try Cursor.from(section, offset);
    const start = all.at;
    var wide = false;
    var length: u64 = try all.int(u32);
    if (length == 0xffffffff) {
        wide = true;
        length = try all.int(u64);
    } else if (length >= 0xfffffff0) return error.Malformed;
    var c: Cursor = .{ .b = try all.take(length) };
    const version = try c.int(u16);
    if (version < 2 or version > 5) return error.Unsupported;
    if (version == 5) {
        if (try c.int(u8) != address_size) return error.Malformed;
        if (try c.int(u8) != 0) return error.Unsupported; // segment selectors
    }
    const header_length = try c.offset(wide);
    var p = try Cursor.from(c.b, std.math.add(u64, c.at, header_length) catch return error.Truncated);
    // The header must not read into the program.
    c.b = c.b[0..p.at];

    const min_length = try c.int(u8);
    const ops_max = if (version >= 4) try c.int(u8) else 1;
    if (ops_max == 0) return error.Malformed;
    const default_stmt = try c.int(u8) != 0;
    const line_base = try c.int(i8);
    const line_range = try c.int(u8);
    const opcode_base = try c.int(u8);
    if (opcode_base == 0) return error.Malformed;
    const lengths = try c.take(opcode_base - 1);

    var dirs: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList(File) = .empty;
    if (version == 5) {
        const r: EntryReader = .{ .c = &c, .wide = wide, .strings = strings };
        inline for (.{ &dirs, &files }, .{ false, true }) |list, whole| {
            const format = try entryFormat(arena, &c);
            const n = try c.uleb();
            // Each entry takes at least a byte.
            if (n != 0 and format.len == 0) return error.Malformed;
            if (n > c.left()) return error.Truncated;
            try list.ensureTotalCapacityPrecise(arena, @intCast(n));
            for (0..@intCast(n)) |_| {
                const f = try r.read(format);
                try list.append(arena, if (whole) f else f.name);
            }
        }
    } else {
        while (true) {
            const s = try c.string();
            if (s.len == 0) break;
            try dirs.append(arena, s);
        }
        while (true) {
            const s = try c.string();
            if (s.len == 0) break;
            const dir = try c.uleb();
            _ = try c.uleb();
            _ = try c.uleb();
            try files.append(arena, .{ .name = s, .dir = dir });
        }
    }

    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(scratch);
    var sequences: std.ArrayList(Sequence) = .empty;
    const initial: Row = .{ .addr = 0, .line = 1, .file = 1, .discriminator = 0, .column = 0, .flags = .{ .is_stmt = default_stmt } };
    var s = initial;
    var op_index: u64 = 0;
    var first: usize = 0;
    var sorted = true;

    while (p.left() > 0) {
        const op = try p.int(u8);
        var emit = false;
        if (op >= opcode_base) {
            if (line_range == 0) return error.Malformed;
            const adjusted = op - opcode_base;
            advance(&s.addr, &op_index, adjusted / line_range, min_length, ops_max);
            s.line +%= @bitCast(@as(i32, line_base) + adjusted % line_range);
            emit = true;
        } else switch (op) {
            0 => {
                var x: Cursor = .{ .b = try p.take(try p.uleb()) };
                if (x.b.len == 0) continue;
                switch (try x.int(u8)) {
                    DW.LNE.end_sequence => {
                        s.flags.end_sequence = true;
                        emit = true;
                    },
                    DW.LNE.set_address => {
                        s.addr = try x.sized(@min(x.left(), 9));
                        op_index = 0;
                    },
                    DW.LNE.define_file => {
                        const name = try x.string();
                        const dir = try x.uleb();
                        try files.append(arena, .{ .name = name, .dir = dir });
                    },
                    DW.LNE.set_discriminator => s.discriminator = std.math.lossyCast(u32, try x.uleb()),
                    else => {},
                }
            },
            DW.LNS.copy => emit = true,
            DW.LNS.advance_pc => advance(&s.addr, &op_index, try p.uleb(), min_length, ops_max),
            DW.LNS.advance_line => s.line +%= @truncate(@as(u64, @bitCast(try p.sleb()))),
            DW.LNS.set_file => s.file = std.math.lossyCast(u32, try p.uleb()),
            DW.LNS.set_column => s.column = std.math.lossyCast(u16, try p.uleb()),
            DW.LNS.negate_stmt => s.flags.is_stmt = !s.flags.is_stmt,
            DW.LNS.set_basic_block => s.flags.basic_block = true,
            DW.LNS.const_add_pc => {
                if (line_range == 0) return error.Malformed;
                advance(&s.addr, &op_index, (255 - opcode_base) / line_range, min_length, ops_max);
            },
            DW.LNS.fixed_advance_pc => {
                s.addr +%= try p.int(u16);
                op_index = 0;
            },
            DW.LNS.set_prologue_end => s.flags.prologue_end = true,
            DW.LNS.set_epilogue_begin => s.flags.epilogue_begin = true,
            DW.LNS.set_isa => _ = try p.uleb(),
            // Later versions may add opcodes; the header says how many operands they have.
            else => for (0..lengths[op - 1]) |_| {
                _ = try p.uleb();
            },
        }
        if (!emit) continue;
        if (rows.items.len > first and s.addr < rows.items[rows.items.len - 1].addr) sorted = false;
        try rows.append(scratch, s);
        if (s.flags.end_sequence) {
            const list = rows.items[first..];
            // The end keeps its place behind rows of the same address.
            if (!sorted) std.mem.sort(Row, list, {}, struct {
                fn before(_: void, a: Row, b: Row) bool {
                    return a.addr < b.addr;
                }
            }.before);
            const low = list[0].addr;
            const high = list[list.len - 1].addr;
            if (high > low and low >= code_start) {
                try sequences.append(arena, .{ .low = low, .high = high, .first = @intCast(first), .count = @intCast(list.len) });
            } else rows.shrinkRetainingCapacity(first);
            first = rows.items.len;
            if (first > std.math.maxInt(u32) / 2) return error.Unsupported;
            sorted = true;
            s = initial;
            op_index = 0;
        } else {
            s.discriminator = 0;
            s.flags.basic_block = false;
            s.flags.prologue_end = false;
            s.flags.epilogue_begin = false;
        }
    }
    // Rows without an end belong to nothing.
    rows.shrinkRetainingCapacity(first);
    std.mem.sortUnstable(Sequence, sequences.items, {}, struct {
        fn before(_: void, a: Sequence, b: Sequence) bool {
            return a.low < b.low;
        }
    }.before);
    return .{
        .version = version,
        .dirs = dirs.items,
        .files = files.items,
        .rows = try arena.dupe(Row, rows.items),
        .sequences = sequences.items,
        .size = all.at - start,
    };
}

fn advance(addr: *u64, op_index: *u64, by: u64, min_length: u8, ops_max: u8) void {
    if (ops_max == 1) {
        addr.* +%= by *% min_length;
        return;
    }
    const n = op_index.* +% by;
    addr.* +%= (n / ops_max) *% min_length;
    op_index.* = n % ops_max;
}
