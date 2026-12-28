//! The operators (ACPI 6.5, 20.2): what follows each in the code, and which it is.
const std = @import("std");

pub const Arg = enum {
    /// How far the operator reaches; what follows lies inside.
    package,
    name,
    byte,
    word,
    dword,
    /// An expression.
    term,
    /// Where a result goes: a name, or nowhere.
    target,
};
pub const What = enum {
    zero,
    one,
    ones,
    byte,
    word,
    dword,
    qword,
    string,
    revision,
    buffer,
    package,
    package_sized,
    name,
    alias,
    external,
    scope,
    device,
    processor,
    power,
    thermal,
    method,
    mutex,
    event,
    region,
    field,
    index_field,
    bank_field,
    bits_of,
    bit_of,
    byte_of,
    word_of,
    dword_of,
    qword_of,
    store,
    add,
    subtract,
    multiply,
    divide,
    modulo,
    shift_left,
    shift_right,
    bit_and,
    nand,
    bit_or,
    nor,
    xor,
    not,
    logical_and,
    logical_or,
    logical_not,
    equal,
    greater,
    less,
    exists,
    if_,
    else_,
    noop,
};
pub const Op = struct { what: What, args: []const Arg = &.{} };

const P = Arg.package;
const N = Arg.name;
const B = Arg.byte;
const T = Arg.term;
const G = Arg.target;
const BINARY = &[_]Arg{ T, T, G };
const PAIR = &[_]Arg{ T, T };
const PART = &[_]Arg{ T, T, N };

pub fn find(b: u8) ?Op {
    return switch (b) {
        0x00 => .{ .what = .zero },
        0x01 => .{ .what = .one },
        0x06 => .{ .what = .alias, .args = &.{ N, N } },
        0x08 => .{ .what = .name, .args = &.{ N, T } },
        0x0A => .{ .what = .byte },
        0x0B => .{ .what = .word },
        0x0C => .{ .what = .dword },
        0x0D => .{ .what = .string },
        0x0E => .{ .what = .qword },
        0x10 => .{ .what = .scope, .args = &.{ P, N } },
        0x11 => .{ .what = .buffer, .args = &.{ P, T } },
        0x12 => .{ .what = .package, .args = &.{ P, B } },
        0x13 => .{ .what = .package_sized, .args = &.{ P, T } },
        0x14 => .{ .what = .method, .args = &.{ P, N, B } },
        0x15 => .{ .what = .external, .args = &.{ N, B, B } },
        0x70 => .{ .what = .store, .args = &.{ T, G } },
        0x72 => .{ .what = .add, .args = BINARY },
        0x74 => .{ .what = .subtract, .args = BINARY },
        0x77 => .{ .what = .multiply, .args = BINARY },
        0x78 => .{ .what = .divide, .args = &.{ T, T, G, G } },
        0x79 => .{ .what = .shift_left, .args = BINARY },
        0x7A => .{ .what = .shift_right, .args = BINARY },
        0x7B => .{ .what = .bit_and, .args = BINARY },
        0x7C => .{ .what = .nand, .args = BINARY },
        0x7D => .{ .what = .bit_or, .args = BINARY },
        0x7E => .{ .what = .nor, .args = BINARY },
        0x7F => .{ .what = .xor, .args = BINARY },
        0x80 => .{ .what = .not, .args = &.{ T, G } },
        0x85 => .{ .what = .modulo, .args = BINARY },
        0x8A => .{ .what = .dword_of, .args = PART },
        0x8B => .{ .what = .word_of, .args = PART },
        0x8C => .{ .what = .byte_of, .args = PART },
        0x8D => .{ .what = .bit_of, .args = PART },
        0x8F => .{ .what = .qword_of, .args = PART },
        0x90 => .{ .what = .logical_and, .args = PAIR },
        0x91 => .{ .what = .logical_or, .args = PAIR },
        0x92 => .{ .what = .logical_not, .args = &.{T} },
        0x93 => .{ .what = .equal, .args = PAIR },
        0x94 => .{ .what = .greater, .args = PAIR },
        0x95 => .{ .what = .less, .args = PAIR },
        0xA0 => .{ .what = .if_, .args = &.{ P, T } },
        0xA1 => .{ .what = .else_, .args = &.{P} },
        0xA3 => .{ .what = .noop },
        0xFF => .{ .what = .ones },
        else => null,
    };
}
/// Those of two bytes, by the second; the first is EXTENDED.
pub const EXTENDED = 0x5B;
pub fn findExtended(b: u8) ?Op {
    return switch (b) {
        0x01 => .{ .what = .mutex, .args = &.{ N, B } },
        0x02 => .{ .what = .event, .args = &.{N} },
        0x12 => .{ .what = .exists, .args = &.{ N, G } },
        0x13 => .{ .what = .bits_of, .args = &.{ T, T, T, N } },
        0x30 => .{ .what = .revision },
        0x80 => .{ .what = .region, .args = &.{ N, B, T, T } },
        0x81 => .{ .what = .field, .args = &.{ P, N, B } },
        0x82 => .{ .what = .device, .args = &.{ P, N } },
        0x83 => .{ .what = .processor, .args = &.{ P, N, B, .dword, B } },
        0x84 => .{ .what = .power, .args = &.{ P, N, B, .word } },
        0x85 => .{ .what = .thermal, .args = &.{ P, N } },
        0x86 => .{ .what = .index_field, .args = &.{ P, N, N, B } },
        0x87 => .{ .what = .bank_field, .args = &.{ P, N, N, T, B } },
        else => null,
    };
}
/// Whether it can stand as an element of a package.
pub fn isData(b: u8) bool {
    return switch (b) {
        0x00, 0x01, 0xFF, 0x0A...0x0E, 0x11...0x13 => true,
        else => false,
    };
}
