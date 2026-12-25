//! BTF, the kernel's description of types (Documentation/bpf/btf.rst). `parse` checks
//! everything that the accessors rely on, so that none of them can read outside the data.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Id = u32;

pub const Kind = enum(u5) {
    void = 0,
    int = 1,
    ptr = 2,
    array = 3,
    @"struct" = 4,
    @"union" = 5,
    @"enum" = 6,
    fwd = 7,
    typedef = 8,
    @"volatile" = 9,
    @"const" = 10,
    restrict = 11,
    func = 12,
    func_proto = 13,
    @"var" = 14,
    datasec = 15,
    float = 16,
    decl_tag = 17,
    type_tag = 18,
    enum64 = 19,

    /// Whether `Type.other` is the number of another type.
    pub fn refers(k: Kind) bool {
        return switch (k) {
            .ptr, .typedef, .@"volatile", .@"const", .restrict, .func, .func_proto, .@"var", .decl_tag, .type_tag => true,
            else => false,
        };
    }

    /// Kinds that only qualify or rename the type they refer to.
    pub fn isAlias(k: Kind) bool {
        return switch (k) {
            .typedef, .@"volatile", .@"const", .restrict, .type_tag => true,
            else => false,
        };
    }
};

pub const Error = error{ BadBtf, OutOfMemory };

/// The kernel's own limits are about 1 million types.
pub const max_types = 1 << 22;
/// How many arrays, qualifiers and structs may be inside each other.
const max_depth = 32;

/// The kernel allows 512. A longer one is refused, so that reading a name costs little.
pub const max_name = 1024;

pub const header_size = 24;

pub const Type = struct {
    name: []const u8,
    kind: Kind,
    /// Of members, parameters, enumerators or variables.
    len: u16,
    /// Members have bit fields, enumerators are signed, or a forward declaration is a union.
    flag: bool,
    /// The size in bytes or another type, depending on the kind.
    size_or_type: u32,
    extra: []const u8,

    fn word(t: Type, at: usize) u32 {
        return std.mem.readInt(u32, t.extra[at * 4 ..][0..4], .little);
    }
};

pub const Member = struct { name: []const u8, type: Id, bit_offset: u32, bit_size: u8 };
pub const Array = struct { element: Id, index: Id, len: u32 };
pub const Int = struct { signed: bool, bit_offset: u8, bits: u8 };
pub const Variable = struct { type: Id, offset: u32, size: u32 };

pub const Btf = struct {
    /// All of it, header included.
    bytes: []const u8,
    types: []const u8,
    strings: []const u8,
    /// Where each type starts. Number 0 is void and has no place.
    offsets: []u32,

    /// Keeps a reference to `bytes`.
    pub fn parse(gpa: Allocator, bytes: []const u8) Error!Btf {
        if (bytes.len < header_size or bytes.len > std.math.maxInt(u32)) return error.BadBtf;
        if (std.mem.readInt(u16, bytes[0..2], .little) != 0xeb9f or bytes[2] != 1) return error.BadBtf;
        const head = std.mem.readInt(u32, bytes[4..8], .little);
        if (head < header_size or head > bytes.len) return error.BadBtf;
        var b: Btf = .{
            .bytes = bytes,
            .types = try part(bytes[head..], bytes[8..16]),
            .strings = try part(bytes[head..], bytes[16..24]),
            .offsets = &.{},
        };
        if (b.strings.len == 0 or b.strings[0] != 0 or b.strings[b.strings.len - 1] != 0) return error.BadBtf;

        var offsets: std.ArrayList(u32) = .empty;
        errdefer offsets.deinit(gpa);
        try offsets.append(gpa, 0);
        var at: usize = 0;
        while (at < b.types.len) {
            if (offsets.items.len >= max_types) return error.BadBtf;
            try offsets.append(gpa, @intCast(at));
            at += try b.measure(at);
        }
        b.offsets = offsets.items;
        // All names first: checking a section looks at the types of its variables.
        for (b.offsets[1..]) |o| if (!b.isName(std.mem.readInt(u32, b.types[o..][0..4], .little))) return error.BadBtf;
        for (1..b.offsets.len) |id| try b.verify(@intCast(id));
        b.offsets = try offsets.toOwnedSlice(gpa);
        return b;
    }

    pub fn deinit(b: *Btf, gpa: Allocator) void {
        gpa.free(b.offsets);
        b.* = undefined;
    }

    fn part(data: []const u8, where: *const [8]u8) Error![]const u8 {
        const off = std.mem.readInt(u32, where[0..4], .little);
        const len = std.mem.readInt(u32, where[4..8], .little);
        if (off > data.len or len > data.len - off) return error.BadBtf;
        return data[off..][0..len];
    }

    /// Bytes from one type to the next.
    fn measure(b: *const Btf, at: usize) Error!usize {
        if (b.types.len - at < 12) return error.BadBtf;
        const info = std.mem.readInt(u32, b.types[at + 4 ..][0..4], .little);
        const len: usize = @as(u16, @truncate(info));
        const kind = std.enums.fromInt(Kind, @as(u5, @truncate(info >> 24))) orelse return error.BadBtf;
        const extra: usize = switch (kind) {
            .void => return error.BadBtf,
            .int, .@"var", .decl_tag => 4,
            .array => 12,
            .@"struct", .@"union", .datasec, .enum64 => len * 12,
            .@"enum", .func_proto => len * 8,
            else => 0,
        };
        if (b.types.len - at - 12 < extra) return error.BadBtf;
        return 12 + extra;
    }

    fn verify(b: *const Btf, id: Id) Error!void {
        const t = b.get(id);
        if (t.kind.refers() and t.size_or_type >= b.offsets.len) return error.BadBtf;
        switch (t.kind) {
            .array => if (t.word(0) >= b.offsets.len or t.word(1) >= b.offsets.len) return error.BadBtf,
            .int => if (t.size_or_type > 16) return error.BadBtf,
            .@"struct", .@"union" => for (0..t.len) |i| {
                if (!b.isName(t.word(i * 3)) or t.word(i * 3 + 1) >= b.offsets.len) return error.BadBtf;
            },
            .@"enum" => for (0..t.len) |i| if (!b.isName(t.word(i * 2))) return error.BadBtf,
            .enum64 => for (0..t.len) |i| if (!b.isName(t.word(i * 3))) return error.BadBtf,
            .func_proto => for (0..t.len) |i| {
                if (!b.isName(t.word(i * 2)) or t.word(i * 2 + 1) >= b.offsets.len) return error.BadBtf;
            },
            .datasec => for (0..t.len) |i| {
                const v = t.word(i * 3);
                if (v >= b.offsets.len or b.get(v).kind != .@"var") return error.BadBtf;
            },
            else => {},
        }
    }

    fn isName(b: *const Btf, off: u32) bool {
        return b.string(off) != null;
    }

    /// `off` can come from outside of the BTF data. Null for one longer than `max_name`.
    pub fn string(b: *const Btf, off: u32) ?[]const u8 {
        if (off >= b.strings.len) return null;
        const rest = b.strings[off..];
        const end = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, max_name + 1)], 0) orelse return null;
        return rest[0..end];
    }

    /// `id` below `offsets.len`: every number in the types is, once `parse` accepted them.
    pub fn get(b: *const Btf, id: Id) Type {
        if (id == 0) return .{ .name = "void", .kind = .void, .len = 0, .flag = false, .size_or_type = 0, .extra = &.{} };
        const at = b.offsets[id];
        const end = if (id + 1 < b.offsets.len) b.offsets[id + 1] else b.types.len;
        const info = std.mem.readInt(u32, b.types[at + 4 ..][0..4], .little);
        return .{
            .name = b.string(std.mem.readInt(u32, b.types[at..][0..4], .little)).?,
            .kind = @enumFromInt(@as(u5, @truncate(info >> 24))),
            .len = @truncate(info),
            .flag = info >> 31 != 0,
            .size_or_type = std.mem.readInt(u32, b.types[at + 8 ..][0..4], .little),
            .extra = b.types[at + 12 .. end],
        };
    }

    pub fn has(b: *const Btf, id: Id) bool {
        return id < b.offsets.len;
    }

    /// Of a struct or union.
    pub fn member(b: *const Btf, t: Type, i: usize) Member {
        const off = t.word(i * 3 + 2);
        return .{
            .name = b.string(t.word(i * 3)).?,
            .type = t.word(i * 3 + 1),
            .bit_offset = if (t.flag) off & 0xffffff else off,
            .bit_size = if (t.flag) @truncate(off >> 24) else 0,
        };
    }

    pub fn array(_: *const Btf, t: Type) Array {
        return .{ .element = t.word(0), .index = t.word(1), .len = t.word(2) };
    }

    pub fn int(_: *const Btf, t: Type) Int {
        const w = t.word(0);
        return .{ .signed = w >> 24 & 1 != 0, .bit_offset = @truncate(w >> 16), .bits = @truncate(w) };
    }

    pub const Enumerator = struct { name: []const u8, value: u64 };

    /// Of an enum of either kind. Negative values are sign-extended.
    pub fn enumerator(b: *const Btf, t: Type, i: usize) Enumerator {
        if (t.kind == .enum64) {
            return .{ .name = b.string(t.word(i * 3)).?, .value = @as(u64, t.word(i * 3 + 2)) << 32 | t.word(i * 3 + 1) };
        }
        const v = t.word(i * 2 + 1);
        return .{ .name = b.string(t.word(i * 2)).?, .value = if (t.flag) @bitCast(@as(i64, @as(i32, @bitCast(v)))) else v };
    }

    /// Of a function prototype.
    pub fn param(b: *const Btf, t: Type, i: usize) struct { name: []const u8, type: Id } {
        return .{ .name = b.string(t.word(i * 2)).?, .type = t.word(i * 2 + 1) };
    }

    /// Of a section.
    pub fn variable(_: *const Btf, t: Type, i: usize) Variable {
        return .{ .type = t.word(i * 3), .offset = t.word(i * 3 + 1), .size = t.word(i * 3 + 2) };
    }

    /// Without typedefs and qualifiers. Null when they go round in a circle.
    pub fn resolve(b: *const Btf, id: Id) ?Id {
        var i = id;
        for (0..max_depth) |_| {
            const t = b.get(i);
            if (!t.kind.isAlias()) return i;
            i = t.size_or_type;
        }
        return null;
    }

    /// In bytes; null for what has no size, or one of 4 GiB or more.
    pub fn size(b: *const Btf, id: Id) ?u32 {
        var i = id;
        var n: u32 = 1;
        for (0..max_depth) |_| {
            const t = b.get(i);
            switch (t.kind) {
                .int, .@"struct", .@"union", .@"enum", .enum64, .datasec, .float => return std.math.mul(u32, n, t.size_or_type) catch null,
                .ptr => return std.math.mul(u32, n, 8) catch null,
                .array => {
                    const a = b.array(t);
                    n = std.math.mul(u32, n, a.len) catch return null;
                    i = a.element;
                },
                .typedef, .@"volatile", .@"const", .restrict, .type_tag, .@"var" => i = t.size_or_type,
                .void, .fwd, .func, .func_proto, .decl_tag => return null,
            }
        }
        return null;
    }

    /// The first type of this kind and name.
    pub fn find(b: *const Btf, kind: Kind, name: []const u8) ?Id {
        for (1..b.offsets.len) |i| {
            const t = b.get(@intCast(i));
            if (t.kind == kind and std.mem.eql(u8, t.name, name)) return @intCast(i);
        }
        return null;
    }
};
