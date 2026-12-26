//! ═══════════════════════════════════════════════════════════════════════════
//! WASM BINARY PARSER - WebAssembly Module Decoder
//! ═══════════════════════════════════════════════════════════════════════════
//!
//! Parses binary WASM format as defined in:
//! https://webassembly.github.io/spec/core/binary/index.html

const std = @import("std");
const types = @import("types.zig");
const validate = @import("validate.zig");

const ValType = types.ValType;
const FuncType = types.FuncType;
const Limits = types.Limits;
const MemType = types.MemType;
const TableType = types.TableType;
const GlobalType = types.GlobalType;
const Import = types.Import;
const Export = types.Export;
const ExternKind = types.ExternKind;
const BlockType = types.BlockType;

/// WASM magic number: \0asm
pub const MAGIC: [4]u8 = .{ 0x00, 0x61, 0x73, 0x6D };
/// WASM version 1
pub const VERSION: [4]u8 = .{ 0x01, 0x00, 0x00, 0x00 };

/// Spec cap on memory size: 2^16 pages == 4 GiB
/// https://webassembly.github.io/spec/core/syntax/types.html#memory-types
pub const MAX_MEMORY_PAGES: u32 = 65536;

// Limits an implementation may set (Core Specification, appendix A.2). These are
// the numbers of the WebAssembly JavaScript Interface, "Implementation-defined
// Limits", which the browsers' engines share, so that a module that loads there
// loads here.
pub const MAX_ITEMS: u32 = 1_000_000;
pub const MAX_SEGMENTS: u32 = 100_000;
pub const MAX_TABLES: u32 = 100_000;
pub const MAX_PARAMS: u32 = 1_000;
pub const MAX_RESULTS: u32 = 1_000;
pub const MAX_FUNC_LOCALS: u32 = 50_000;
pub const MAX_FUNC_BODY: u32 = 7_654_321;
/// Less than the engines take: a decoded module can be 16 times its bytes.
pub const MAX_MODULE: usize = 64 << 20;
/// Not in that list; the engines use this number.
pub const MAX_BR_TABLE: u32 = 65_520;

/// Section IDs
pub const SectionId = enum(u8) {
    custom = 0,
    type = 1,
    import = 2,
    function = 3,
    table = 4,
    memory = 5,
    global = 6,
    @"export" = 7,
    start = 8,
    element = 9,
    code = 10,
    data = 11,
    data_count = 12,
    _,
};

/// A decoded and validated module, made by `parse`. It borrows from the bytes it
/// was parsed from, which must live as long as it does.
pub const Module = struct {
    allocator: std.mem.Allocator,

    types: []FuncType = &.{},
    imports: []Import = &.{},
    import_func_count: u32 = 0,
    import_table_count: u32 = 0,
    import_mem_count: u32 = 0,
    import_global_count: u32 = 0,
    /// Type indices of the module's own functions.
    func_types: []u32 = &.{},
    tables: []TableType = &.{},
    memories: []MemType = &.{},
    globals: []Global = &.{},
    exports: []Export = &.{},
    start: ?u32 = null,
    elements: []types.Elem = &.{},
    codes: []Code = &.{},
    datas: []types.Data = &.{},
    data_count: ?u32 = null,
    custom_sections: []CustomSection = &.{},

    // The index spaces, imports first.
    /// Type index of each function.
    funcs: []u32 = &.{},
    /// The place in `imports` of each imported function.
    import_funcs: []u32 = &.{},
    tables_all: []TableType = &.{},
    mems: []MemType = &.{},
    globals_all: []GlobalType = &.{},

    pub const Global = struct {
        type: GlobalType,
        init: []const u8,
    };

    pub const Code = struct {
        locals: []LocalDecl,
        body: []const u8,
        /// Without the parameters.
        local_count: u32,
        max_height: u32 = 0,
        jumps: []validate.Jump = &.{},
    };

    pub const LocalDecl = struct {
        count: u32,
        val_type: ValType,
        /// Sum of the counts up to and with this one.
        end: u32,
    };

    pub const CustomSection = struct {
        name: []const u8,
        data: []const u8,
    };

    pub fn deinit(self: *Module) void {
        const a = self.allocator;
        for (self.types) |t| freeType(a, t);
        a.free(self.types);
        a.free(self.imports);
        a.free(self.func_types);
        a.free(self.tables);
        a.free(self.memories);
        a.free(self.globals);
        a.free(self.exports);
        for (self.codes) |c| {
            a.free(c.locals);
            a.free(c.jumps);
        }
        a.free(self.codes);
        a.free(self.custom_sections);
        a.free(self.datas);
        for (self.elements) |e| freeElem(a, e);
        a.free(self.elements);
        a.free(self.funcs);
        a.free(self.import_funcs);
        a.free(self.tables_all);
        a.free(self.mems);
        a.free(self.globals_all);
    }

    /// Get function count (imports + defined)
    pub fn funcCount(self: *const Module) u32 {
        return @intCast(self.funcs.len);
    }

    /// Get function type by function index
    pub fn getFuncType(self: *const Module, func_idx: u32) ?FuncType {
        if (func_idx >= self.funcs.len) return null;
        return self.types[self.funcs[func_idx]];
    }

    /// Find export by name
    pub fn findExport(self: *const Module, name: []const u8) ?Export {
        for (self.exports) |e| {
            if (std.mem.eql(u8, e.name, name)) {
                return e;
            }
        }
        return null;
    }

    /// Get import by function index (for imported functions)
    pub fn getImport(self: *const Module, func_idx: u32) ?Import {
        if (func_idx >= self.import_funcs.len) return null;
        return self.imports[self.import_funcs[func_idx]];
    }
};

fn freeType(a: std.mem.Allocator, t: FuncType) void {
    a.free(t.params);
    a.free(t.results);
}

fn freeElem(a: std.mem.Allocator, e: types.Elem) void {
    switch (e.init) {
        inline else => |list| a.free(list),
    }
}

/// Binary reader with LEB128 support
pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn init(data: []const u8) Reader {
        return .{ .data = data };
    }

    pub fn remaining(self: *const Reader) usize {
        return if (self.pos < self.data.len) self.data.len - self.pos else 0;
    }

    pub fn isEof(self: *const Reader) bool {
        return self.pos >= self.data.len;
    }

    pub fn readByte(self: *Reader) !u8 {
        if (self.pos >= self.data.len) return error.UnexpectedEof;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    pub fn readBytes(self: *Reader, len: usize) ![]const u8 {
        // Overflow-safe: `len` is decoded from the module (attacker-controlled),
        // so `pos + len` must not wrap before the comparison.
        const end = std.math.add(usize, self.pos, len) catch return error.UnexpectedEof;
        if (end > self.data.len) return error.UnexpectedEof;
        const bytes = self.data[self.pos..][0..len];
        self.pos = end;
        return bytes;
    }

    pub fn peekByte(self: *const Reader) !u8 {
        if (self.pos >= self.data.len) return error.UnexpectedEof;
        return self.data[self.pos];
    }

    /// Read unsigned LEB128 (u32).
    ///
    /// Spec: https://webassembly.github.io/spec/core/binary/values.html#integers
    /// A `u32` is encoded in at most `ceil(32/7) == 5` bytes, and the final
    /// byte must not set bits above the 32-bit value range. Both are enforced:
    /// an over-long encoding or a 5th byte wider than 4 value bits is
    /// malformed and rejected rather than silently truncated.
    ///
    /// `shift` is a `usize` (not `u5`) so the loop bookkeeping can exceed the
    /// shift-operand width without overflow-panicking on untrusted input.
    pub fn readU32(self: *Reader) !u32 {
        var result: u32 = 0;
        var shift: usize = 0;

        while (true) {
            const byte = try self.readByte();
            const payload: u32 = byte & 0x7F;

            if (shift >= 32) return error.InvalidLeb128; // over-long
            // On the final (5th) byte only 32-28 == 4 value bits may be set.
            const room: usize = 32 - shift;
            if (room < 7 and payload >= (@as(u32, 1) << @intCast(room))) return error.InvalidLeb128;

            result |= payload << @intCast(shift);

            if (byte & 0x80 == 0) break;
            shift += 7;
        }

        return result;
    }

    /// Read signed LEB128 (i32).
    ///
    /// At most 5 bytes; the final byte must be a valid sign extension of the
    /// remaining value bits (spec `sN` well-formedness), so `0xFF 0xFF 0xFF
    /// 0xFF 0x7F`-style over-wide encodings are rejected.
    pub fn readI32(self: *Reader) !i32 {
        return @truncate(try self.readSigned(32));
    }

    /// Read signed LEB128 (i64).
    pub fn readI64(self: *Reader) !i64 {
        return try self.readSigned(64);
    }

    /// Shared signed-LEB128 decoder for `bits` in {32, 33, 64}.
    fn readSigned(self: *Reader, comptime bits: u7) !i64 {
        var result: i64 = 0;
        var shift: usize = 0;

        while (true) {
            const byte = try self.readByte();
            const payload: i64 = byte & 0x7F;

            if (shift >= bits) return error.InvalidLeb128; // over-long

            const room: u7 = bits - @as(u7, @intCast(shift));
            if (room < 7) {
                // Final byte: the value bits that survive must be a proper
                // sign extension — all the bits above `room` must equal the
                // sign bit of the truncated value.
                if (byte & 0x80 != 0) return error.InvalidLeb128;
                const sign_bit: u8 = @as(u8, 1) << @intCast(room - 1);
                const high_mask: u8 = @truncate(~((@as(u16, 1) << @intCast(room)) - 1) & 0x7F);
                const high = (byte & 0x7F) & high_mask;
                if (byte & sign_bit != 0) {
                    if (high != high_mask) return error.InvalidLeb128;
                } else {
                    if (high != 0) return error.InvalidLeb128;
                }
            }

            result |= payload << @intCast(shift);
            shift += 7;

            if (byte & 0x80 == 0) {
                if (shift < 64 and (byte & 0x40) != 0) {
                    result |= @as(i64, -1) << @intCast(shift);
                }
                break;
            }
        }

        return result;
    }

    pub fn readF32(self: *Reader) !f32 {
        const bytes = try self.readBytes(4);
        return @bitCast(std.mem.readInt(u32, bytes[0..4], .little));
    }

    pub fn readF64(self: *Reader) !f64 {
        const bytes = try self.readBytes(8);
        return @bitCast(std.mem.readInt(u64, bytes[0..8], .little));
    }

    pub fn readName(self: *Reader) ![]const u8 {
        const name = try self.readBytes(try self.readU32());
        if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidUtf8;
        return name;
    }

    pub fn readValType(self: *Reader) !ValType {
        const byte = try self.readByte();
        return std.enums.fromInt(ValType, byte) orelse error.InvalidValType;
    }

    pub fn readRefType(self: *Reader) !ValType {
        const t = try self.readValType();
        return if (t.isRef()) t else error.InvalidValType;
    }

    pub fn readBlockType(self: *Reader) !BlockType {
        const byte = try self.peekByte();

        if (byte == 0x40) {
            _ = try self.readByte();
            return .{ .empty = {} };
        }

        // Try as value type
        if (std.enums.fromInt(ValType, byte)) |vt| {
            _ = try self.readByte();
            return .{ .val_type = vt };
        }

        // Otherwise a type index, encoded as a signed 33-bit number.
        const idx = try self.readSigned(33);
        if (idx < 0) return error.InvalidBlockType;
        return .{ .type_idx = @intCast(idx) };
    }

    /// Spec: limits are `0x00 n` or `0x01 n m`, and `n <= m` must hold.
    /// Any other flag byte is malformed; an inverted range is malformed.
    /// Rejecting both here keeps every downstream allocation sane.
    pub fn readLimits(self: *Reader) !Limits {
        const flags = try self.readByte();
        if (flags != 0x00 and flags != 0x01) return error.InvalidLimits;

        const min = try self.readU32();

        if (flags == 0x01) {
            const max = try self.readU32();
            if (max < min) return error.InvalidLimits;
            return .{ .min = min, .max = max };
        }

        return .{ .min = min };
    }

    /// Memory limits are additionally capped at 2^16 pages (4 GiB) by the
    /// spec. Without this a module declaring `min = 0xFFFFFFFF` pages would
    /// have `Memory.init` attempt a 256 TiB allocation.
    pub fn readMemType(self: *Reader) !MemType {
        const limits = try self.readLimits();
        if (limits.min > MAX_MEMORY_PAGES) return error.InvalidLimits;
        if (limits.max) |max| {
            if (max > MAX_MEMORY_PAGES) return error.InvalidLimits;
        }
        return .{ .limits = limits };
    }

    pub fn readTableType(self: *Reader) !TableType {
        const elem_type = try self.readRefType();
        const limits = try self.readLimits();
        return .{ .elem_type = elem_type, .limits = limits };
    }

    /// Reject a declared item count that cannot possibly be backed by the
    /// bytes that remain. Every vector element costs at least one byte on the
    /// wire, so `count > remaining()` is malformed by construction. Without
    /// this a 5-byte module claiming `0xFFFFFFFF` entries drives a
    /// multi-gigabyte up-front allocation before the first read fails.
    pub fn readCount(self: *Reader) !u32 {
        const count = try self.readU32();
        if (count > self.remaining()) return error.CountExceedsSection;
        return count;
    }

    /// A count with a limit of this implementation.
    pub fn readVec(self: *Reader, max: u32) !u32 {
        const count = try self.readCount();
        if (count > max) return error.TooMany;
        return count;
    }

    pub fn readGlobalType(self: *Reader) !GlobalType {
        const val_type = try self.readValType();
        const mut_byte = try self.readByte();
        if (mut_byte > 1) return error.InvalidGlobal;
        return .{
            .val_type = val_type,
            .mutable = mut_byte == 0x01,
        };
    }
};

pub const DecodeError = error{
    InvalidMagic,
    InvalidVersion,
    InvalidSection,
    InvalidFuncType,
    InvalidImport,
    InvalidExport,
    InvalidCode,
    InvalidGlobal,
    InvalidData,
    InvalidElement,
    UnexpectedEof,
    /// More of something than this implementation takes.
    TooMany,
    OutOfMemory,
};

pub const ParseError = DecodeError || validate.Error;

/// Decode and validate a module. It keeps slices of `data`.
pub fn parse(allocator: std.mem.Allocator, data: []const u8) ParseError!Module {
    var module = try decode(allocator, data);
    errdefer module.deinit();
    try validate.module(&module, allocator);
    return module;
}

fn List(comptime T: type) type {
    return std.ArrayList(T);
}

/// The error of a section, unless the fault is not in the bytes.
fn as(e: anyerror, section: DecodeError) DecodeError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooMany => error.TooMany,
        else => section,
    };
}

fn decode(allocator: std.mem.Allocator, data: []const u8) DecodeError!Module {
    if (data.len > MAX_MODULE) return error.TooMany;
    var reader = Reader.init(data);

    const magic = reader.readBytes(4) catch return error.InvalidMagic;
    if (!std.mem.eql(u8, magic, &MAGIC)) return error.InvalidMagic;
    const version = reader.readBytes(4) catch return error.InvalidVersion;
    if (!std.mem.eql(u8, version, &VERSION)) return error.InvalidVersion;

    var module = Module{ .allocator = allocator };
    errdefer module.deinit();

    var custom: List(Module.CustomSection) = .empty;
    defer custom.deinit(allocator);

    // Binary Format §5.5.2: each section at most once and in this order, custom
    // sections anywhere. The data count stands before the code that needs it.
    const order = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 10 };
    var last: u8 = 0;

    while (!reader.isEof()) {
        const id = try reader.readByte();
        if (id >= order.len) return error.InvalidSection;
        if (id != 0) {
            if (order[id] <= last) return error.InvalidSection;
            last = order[id];
        }
        const size = reader.readU32() catch return error.InvalidSection;
        var r = Reader.init(try reader.readBytes(size));
        const section: SectionId = @enumFromInt(id);
        switch (section) {
            .custom => {
                const name = r.readName() catch return error.InvalidSection;
                if (custom.items.len == MAX_ITEMS) return error.TooMany;
                try custom.append(allocator, .{ .name = name, .data = r.data[r.pos..] });
                continue;
            },
            .type => module.types = try vec(FuncType, allocator, &r, MAX_ITEMS, parseType, freeType, error.InvalidFuncType),
            .import => module.imports = try vec(Import, allocator, &r, MAX_ITEMS, parseImport, null, error.InvalidImport),
            .function => module.func_types = try vec(u32, allocator, &r, MAX_ITEMS, parseIndex, null, error.InvalidSection),
            .table => module.tables = try vec(TableType, allocator, &r, MAX_TABLES, parseTable, null, error.InvalidSection),
            .memory => module.memories = try vec(MemType, allocator, &r, MAX_TABLES, parseMemory, null, error.InvalidSection),
            .global => module.globals = try vec(Module.Global, allocator, &r, MAX_ITEMS, parseGlobal, null, error.InvalidGlobal),
            .@"export" => module.exports = try vec(Export, allocator, &r, MAX_ITEMS, parseExport, null, error.InvalidExport),
            .start => module.start = r.readU32() catch return error.InvalidSection,
            .element => module.elements = try vec(types.Elem, allocator, &r, MAX_SEGMENTS, parseElement, freeElem, error.InvalidElement),
            .code => module.codes = try vec(Module.Code, allocator, &r, MAX_ITEMS, parseCode, freeCode, error.InvalidCode),
            .data => module.datas = try vec(types.Data, allocator, &r, MAX_SEGMENTS, parseDataEntry, null, error.InvalidData),
            .data_count => module.data_count = r.readU32() catch return error.InvalidSection,
            _ => return error.InvalidSection,
        }
        if (!r.isEof()) return error.InvalidSection;
    }

    if (module.codes.len != module.func_types.len) return error.InvalidCode;
    if (module.data_count) |n| if (n != module.datas.len) return error.InvalidData;
    module.custom_sections = try custom.toOwnedSlice(allocator);
    try indexSpaces(&module);
    return module;
}

fn vec(
    comptime T: type,
    allocator: std.mem.Allocator,
    r: *Reader,
    max: u32,
    comptime item: anytype,
    comptime free: ?fn (std.mem.Allocator, T) void,
    comptime fault: DecodeError,
) DecodeError![]T {
    const count = r.readVec(max) catch |e| return as(e, error.InvalidSection);
    const list = try allocator.alloc(T, count);
    var done: usize = 0;
    errdefer {
        if (free) |f| for (list[0..done]) |x| f(allocator, x);
        allocator.free(list);
    }
    for (list) |*x| {
        x.* = item(allocator, r) catch |e| return as(e, fault);
        done += 1;
    }
    return list;
}

fn indexSpaces(m: *Module) DecodeError!void {
    for (m.imports) |imp| switch (imp.desc) {
        .func => m.import_func_count += 1,
        .table => m.import_table_count += 1,
        .mem => m.import_mem_count += 1,
        .global => m.import_global_count += 1,
    };
    const a = m.allocator;
    m.funcs = try a.alloc(u32, m.import_func_count + m.func_types.len);
    m.import_funcs = try a.alloc(u32, m.import_func_count);
    m.tables_all = try a.alloc(TableType, m.import_table_count + m.tables.len);
    m.mems = try a.alloc(MemType, m.import_mem_count + m.memories.len);
    m.globals_all = try a.alloc(GlobalType, m.import_global_count + m.globals.len);
    var f: usize = 0;
    var t: usize = 0;
    var mem: usize = 0;
    var g: usize = 0;
    for (m.imports, 0..) |imp, i| switch (imp.desc) {
        .func => |x| {
            m.funcs[f] = x;
            m.import_funcs[f] = @intCast(i);
            f += 1;
        },
        .table => |x| {
            m.tables_all[t] = x;
            t += 1;
        },
        .mem => |x| {
            m.mems[mem] = x;
            mem += 1;
        },
        .global => |x| {
            m.globals_all[g] = x;
            g += 1;
        },
    };
    @memcpy(m.funcs[f..], m.func_types);
    @memcpy(m.tables_all[t..], m.tables);
    @memcpy(m.mems[mem..], m.memories);
    for (m.globals_all[g..], m.globals) |*to, from| to.* = from.type;
}

fn parseIndex(_: std.mem.Allocator, r: *Reader) !u32 {
    return r.readU32();
}

fn parseTable(_: std.mem.Allocator, r: *Reader) !TableType {
    return r.readTableType();
}

fn parseMemory(_: std.mem.Allocator, r: *Reader) !MemType {
    return r.readMemType();
}

fn parseType(allocator: std.mem.Allocator, reader: *Reader) !FuncType {
    const form = try reader.readByte();
    if (form != 0x60) return error.InvalidFuncType;

    const params = try valTypes(allocator, reader, MAX_PARAMS);
    errdefer allocator.free(params);
    return .{ .params = params, .results = try valTypes(allocator, reader, MAX_RESULTS) };
}

fn valTypes(allocator: std.mem.Allocator, reader: *Reader, max: u32) ![]ValType {
    const list = try allocator.alloc(ValType, try reader.readVec(max));
    errdefer allocator.free(list);
    for (list) |*t| t.* = try reader.readValType();
    return list;
}

fn parseImport(_: std.mem.Allocator, reader: *Reader) !Import {
    const module_name = try reader.readName();
    const name = try reader.readName();
    const kind = std.enums.fromInt(ExternKind, try reader.readByte()) orelse
        return error.InvalidImport;
    return .{
        .module = module_name,
        .name = name,
        .desc = switch (kind) {
            .func => .{ .func = try reader.readU32() },
            .table => .{ .table = try reader.readTableType() },
            .mem => .{ .mem = try reader.readMemType() },
            .global => .{ .global = try reader.readGlobalType() },
        },
    };
}

fn parseExport(_: std.mem.Allocator, reader: *Reader) !Export {
    const name = try reader.readName();
    const kind = std.enums.fromInt(ExternKind, try reader.readByte()) orelse
        return error.InvalidExport;
    return .{ .name = name, .desc = .{ .kind = kind, .idx = try reader.readU32() } };
}

fn parseGlobal(_: std.mem.Allocator, reader: *Reader) !Module.Global {
    const gt = try reader.readGlobalType();
    return .{ .type = gt, .init = try readConstExpr(reader) };
}

/// Binary Format §5.5.13: the declared size bounds the function. The validator
/// reads the body and refuses one whose last `end` is not its last byte.
fn parseCode(allocator: std.mem.Allocator, reader: *Reader) !Module.Code {
    const size = try reader.readU32();
    if (size > MAX_FUNC_BODY) return error.TooMany;
    var r = Reader.init(try reader.readBytes(size));

    const locals = try allocator.alloc(Module.LocalDecl, try r.readVec(MAX_FUNC_LOCALS));
    errdefer allocator.free(locals);
    var total: u64 = 0;
    for (locals) |*l| {
        l.count = try r.readU32();
        l.val_type = try r.readValType();
        total += l.count;
        // More than a u32 holds is malformed; the limit is ours.
        if (total > std.math.maxInt(u32)) return error.InvalidCode;
        if (total > MAX_FUNC_LOCALS) return error.TooMany;
        l.end = @intCast(total);
    }
    return .{ .locals = locals, .body = r.data[r.pos..], .local_count = @intCast(total) };
}

fn freeCode(allocator: std.mem.Allocator, code: Module.Code) void {
    allocator.free(code.locals);
}

/// The bytes of a constant expression with its `end`, borrowed from the
/// reader's buffer. Every constant opcode's immediates are consumed, or an
/// immediate byte gets mistaken for the terminator.
fn readConstExpr(reader: *Reader) ![]const u8 {
    const start = reader.pos;
    while (true) {
        switch (try reader.readByte()) {
            0x0B => break, // end
            0x41 => _ = try reader.readI32(), // i32.const
            0x42 => _ = try reader.readI64(), // i64.const
            0x43 => _ = try reader.readBytes(4), // f32.const
            0x44 => _ = try reader.readBytes(8), // f64.const
            0x23, 0xD2 => _ = try reader.readU32(), // global.get, ref.func
            0xD0 => _ = try reader.readRefType(), // ref.null
            else => return error.InvalidConstExpr,
        }
    }
    return reader.data[start..reader.pos];
}

/// Parse one element segment.
///
/// Spec: https://webassembly.github.io/spec/core/binary/modules.html#element-section
/// The flags field selects among seven encodings (0..7); the bit meanings are
/// bit0 = passive/declarative, bit1 = explicit table index / declarative,
/// bit2 = element expressions rather than function indices.
fn parseElement(allocator: std.mem.Allocator, reader: *Reader) !types.Elem {
    const flags = try reader.readU32();
    if (flags > 7) return error.InvalidElement;

    const uses_expressions = (flags & 0x04) != 0;
    const is_passive_or_declarative = (flags & 0x01) != 0;
    const has_explicit_table = (flags & 0x02) != 0;

    const mode: types.Elem.Mode = if (is_passive_or_declarative)
        (if (has_explicit_table) .declarative else .passive)
    else
        .{ .active = .{
            .table_idx = if (has_explicit_table) try reader.readU32() else 0,
            .offset = .{ .instrs = try readConstExpr(reader) },
        } };

    // Element kind / reference type byte. Present for every form except the
    // two "active, table 0" shorthands (flags 0 and 4).
    var elem_type: ValType = .funcref;
    if (flags != 0 and flags != 4) {
        if (uses_expressions) {
            elem_type = try reader.readRefType();
        } else if (try reader.readByte() != 0x00) {
            return error.InvalidElement; // only elemkind 0 (funcref) exists
        }
    }

    const count = try reader.readCount();
    if (uses_expressions) {
        const list = try allocator.alloc(types.InitExpr, count);
        errdefer allocator.free(list);
        for (list) |*x| x.* = .{ .instrs = try readConstExpr(reader) };
        return .{ .type = elem_type, .init = .{ .exprs = list }, .mode = mode };
    }
    const list = try allocator.alloc(u32, count);
    errdefer allocator.free(list);
    for (list) |*x| x.* = try reader.readU32();
    return .{ .type = elem_type, .init = .{ .funcs = list }, .mode = mode };
}

fn parseDataEntry(_: std.mem.Allocator, reader: *Reader) !types.Data {
    const flags = try reader.readU32();
    if (flags > 2) return error.InvalidData;
    const mode: types.Data.Mode = if (flags == 1) .passive else .{ .active = .{
        .mem_idx = if (flags == 2) try reader.readU32() else 0,
        .offset = .{ .instrs = try readConstExpr(reader) },
    } };
    return .{ .init = try reader.readBytes(try reader.readU32()), .mode = mode };
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "LEB128 decoding" {
    // Test unsigned LEB128
    var reader = Reader.init(&[_]u8{ 0xE5, 0x8E, 0x26 }); // 624485
    try std.testing.expectEqual(@as(u32, 624485), try reader.readU32());

    // Test signed LEB128
    reader = Reader.init(&[_]u8{ 0x9B, 0xF1, 0x59 }); // -624485
    try std.testing.expectEqual(@as(i32, -624485), try reader.readI32());
}

test "parse minimal module" {
    // Minimal valid WASM module (just magic + version)
    const minimal = MAGIC ++ VERSION;
    var module = try parse(std.testing.allocator, &minimal);
    defer module.deinit();

    try std.testing.expectEqual(@as(usize, 0), module.types.len);
}
