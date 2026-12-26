//! .debug_abbrev: the shapes that the entries of .debug_info have.

const std = @import("std");
const bytes = @import("bytes.zig");
const DW = std.dwarf;

/// The attributes this library reads. The others are skipped.
pub const At = enum(u8) {
    sibling,
    location,
    name,
    byte_size,
    bit_size,
    stmt_list,
    low_pc,
    high_pc,
    language,
    comp_dir,
    const_value,
    @"inline",
    producer,
    upper_bound,
    abstract_origin,
    artificial,
    count,
    data_member_location,
    decl_file,
    decl_line,
    declaration,
    encoding,
    external,
    frame_base,
    specification,
    type,
    ranges,
    entry_pc,
    data_bit_offset,
    /// Of DWARF 2 and 3: from the highest bit of the storage unit.
    bit_offset,
    byte_stride,
    lower_bound,
    enum_class,
    call_file,
    call_line,
    call_column,
    /// DW_AT_GNU_discriminator, of an inlined call.
    call_discriminator,
    call_value,
    call_return_pc,
    call_origin,
    signature,
    str_offsets_base,
    addr_base,
    rnglists_base,
    loclists_base,
    linkage_name,
    discr,
    discr_value,
    containing_type,
    /// Not read.
    other,

    pub fn of(id: u64) At {
        return switch (id) {
            DW.AT.sibling => .sibling,
            DW.AT.location => .location,
            DW.AT.name => .name,
            DW.AT.byte_size => .byte_size,
            DW.AT.bit_size => .bit_size,
            DW.AT.stmt_list => .stmt_list,
            DW.AT.low_pc => .low_pc,
            DW.AT.high_pc => .high_pc,
            DW.AT.language => .language,
            DW.AT.comp_dir => .comp_dir,
            DW.AT.const_value => .const_value,
            DW.AT.@"inline" => .@"inline",
            DW.AT.producer => .producer,
            DW.AT.upper_bound => .upper_bound,
            DW.AT.abstract_origin => .abstract_origin,
            DW.AT.artificial => .artificial,
            DW.AT.count => .count,
            DW.AT.data_member_location => .data_member_location,
            DW.AT.decl_file => .decl_file,
            DW.AT.decl_line => .decl_line,
            DW.AT.declaration => .declaration,
            DW.AT.encoding => .encoding,
            DW.AT.external => .external,
            DW.AT.frame_base => .frame_base,
            DW.AT.specification => .specification,
            DW.AT.type => .type,
            DW.AT.ranges => .ranges,
            DW.AT.entry_pc => .entry_pc,
            DW.AT.data_bit_offset => .data_bit_offset,
            0x0c => .bit_offset,
            0x51 => .byte_stride,
            0x22 => .lower_bound,
            0x6d => .enum_class,
            DW.AT.call_file => .call_file,
            DW.AT.call_line => .call_line,
            DW.AT.call_column => .call_column,
            0x2136 => .call_discriminator,
            0x7e, 0x2111 => .call_value, // DW_AT_GNU_call_site_value
            0x7d => .call_return_pc,
            0x7f => .call_origin,
            0x69 => .signature,
            0x72 => .str_offsets_base,
            0x73 => .addr_base,
            0x74 => .rnglists_base,
            0x8c => .loclists_base,
            0x6e, 0x2007 => .linkage_name, // DW_AT_MIPS_linkage_name
            0x15 => .discr,
            0x16 => .discr_value,
            0x1d => .containing_type,
            else => .other,
        };
    }
};

pub const Attr = struct {
    at: At,
    form: u16,
    /// Of DW_FORM_implicit_const.
    value: i64,
};

pub const Abbrev = struct {
    tag: u16,
    children: bool,
    attrs: []const Attr,
};

pub const Table = struct {
    /// Producers number them from 1 upwards; `others` has the rest.
    list: []const Abbrev,
    others: std.AutoHashMapUnmanaged(u64, Abbrev),

    pub fn get(t: *const Table, code: u64) ?*const Abbrev {
        if (code -% 1 < t.list.len) return &t.list[@intCast(code - 1)];
        return t.others.getPtr(code);
    }
};

/// Attributes can take no bytes in an entry, so that a short file could ask for endless work.
/// Producers use about 30 at most.
const attrs_max = 256;

/// Reads the table that starts at the cursor.
pub fn parse(arena: std.mem.Allocator, c: *bytes.Cursor) (bytes.Error || std.mem.Allocator.Error)!Table {
    var list: std.ArrayList(Abbrev) = .empty;
    var others: std.AutoHashMapUnmanaged(u64, Abbrev) = .empty;
    var attrs: std.ArrayList(Attr) = .empty;
    while (true) {
        const code = try c.uleb();
        if (code == 0) break;
        const tag = std.math.cast(u16, try c.uleb()) orelse return error.Malformed;
        const children = try c.int(u8) != 0;
        attrs = .empty;
        while (true) {
            const id = try c.uleb();
            const form = std.math.cast(u16, try c.uleb()) orelse return error.Malformed;
            if (id == 0 and form == 0) break;
            if (attrs.items.len == attrs_max) return error.Malformed;
            try attrs.append(arena, .{ .at = .of(id), .form = form, .value = if (form == DW.FORM.implicit_const) try c.sleb() else 0 });
        }
        const a: Abbrev = .{ .tag = tag, .children = children, .attrs = try attrs.toOwnedSlice(arena) };
        if (code == list.items.len + 1) {
            try list.append(arena, a);
        } else {
            const slot = try others.getOrPut(arena, code);
            if (!slot.found_existing) slot.value_ptr.* = a;
        }
    }
    return .{ .list = list.items, .others = others };
}
