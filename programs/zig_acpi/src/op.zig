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
    /// What is meant, not its value: a name, a local, an element.
    super,
    /// The same for a result, which may go nowhere.
    target,
};
pub const What = enum { zero, one, ones, byte, word, dword, qword, string, revision, buffer, package, package_sized, name, alias, external, scope, device, processor, power, thermal, method, mutex, event, region, table_region, field, index_field, bank_field, bits_of, bit_of, byte_of, word_of, dword_of, qword_of, store, copy, add, subtract, multiply, divide, modulo, shift_left, shift_right, bit_and, nand, bit_or, nor, xor, not, increment, decrement, first_left, first_right, from_bcd, to_bcd, logical_and, logical_or, logical_not, equal, greater, less, match, exists, ref_of, deref_of, index, size_of, type_of, join, join_resources, middle, to_buffer, to_decimal, to_hex, to_integer, to_string, if_, else_, while_, noop, break_, continue_, return_, call, osi, local, argument, debug, sleep, stall, timer, acquire, release, signal, wait, reset, notify, fatal, load, load_table, unload };
pub const Op = struct { what: What, args: []const Arg = &.{} };

const P = Arg.package;
const N = Arg.name;
const B = Arg.byte;
const T = Arg.term;
const S = Arg.super;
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
        0x60...0x67 => .{ .what = .local },
        0x68...0x6E => .{ .what = .argument },
        0x70 => .{ .what = .store, .args = &.{ T, G } },
        0x71 => .{ .what = .ref_of, .args = &.{S} },
        0x72 => .{ .what = .add, .args = BINARY },
        0x73 => .{ .what = .join, .args = BINARY },
        0x74 => .{ .what = .subtract, .args = BINARY },
        0x75 => .{ .what = .increment, .args = &.{S} },
        0x76 => .{ .what = .decrement, .args = &.{S} },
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
        0x81 => .{ .what = .first_left, .args = &.{ T, G } },
        0x82 => .{ .what = .first_right, .args = &.{ T, G } },
        0x83 => .{ .what = .deref_of, .args = &.{T} },
        0x84 => .{ .what = .join_resources, .args = BINARY },
        0x85 => .{ .what = .modulo, .args = BINARY },
        0x86 => .{ .what = .notify, .args = &.{ S, T } },
        0x87 => .{ .what = .size_of, .args = &.{S} },
        0x88 => .{ .what = .index, .args = BINARY },
        0x89 => .{ .what = .match, .args = &.{ T, B, T, B, T, T } },
        0x8A => .{ .what = .dword_of, .args = PART },
        0x8B => .{ .what = .word_of, .args = PART },
        0x8C => .{ .what = .byte_of, .args = PART },
        0x8D => .{ .what = .bit_of, .args = PART },
        0x8E => .{ .what = .type_of, .args = &.{S} },
        0x8F => .{ .what = .qword_of, .args = PART },
        0x90 => .{ .what = .logical_and, .args = PAIR },
        0x91 => .{ .what = .logical_or, .args = PAIR },
        0x92 => .{ .what = .logical_not, .args = &.{T} },
        0x93 => .{ .what = .equal, .args = PAIR },
        0x94 => .{ .what = .greater, .args = PAIR },
        0x95 => .{ .what = .less, .args = PAIR },
        0x96 => .{ .what = .to_buffer, .args = &.{ T, G } },
        0x97 => .{ .what = .to_decimal, .args = &.{ T, G } },
        0x98 => .{ .what = .to_hex, .args = &.{ T, G } },
        0x99 => .{ .what = .to_integer, .args = &.{ T, G } },
        0x9C => .{ .what = .to_string, .args = BINARY },
        0x9D => .{ .what = .copy, .args = &.{ T, S } },
        0x9E => .{ .what = .middle, .args = &.{ T, T, T, G } },
        0x9F => .{ .what = .continue_ },
        0xA0 => .{ .what = .if_, .args = &.{ P, T } },
        0xA1 => .{ .what = .else_, .args = &.{P} },
        0xA2 => .{ .what = .while_, .args = &.{ P, T } },
        0xA3, 0xCC => .{ .what = .noop },
        0xA4 => .{ .what = .return_, .args = &.{T} },
        0xA5 => .{ .what = .break_ },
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
        0x12 => .{ .what = .exists, .args = &.{ S, G } },
        0x13 => .{ .what = .bits_of, .args = &.{ T, T, T, N } },
        0x1F => .{ .what = .load_table, .args = &.{ T, T, T, T, T, T } },
        0x20 => .{ .what = .load, .args = &.{ N, G } },
        0x21 => .{ .what = .stall, .args = &.{T} },
        0x22 => .{ .what = .sleep, .args = &.{T} },
        0x23 => .{ .what = .acquire, .args = &.{ S, .word } },
        0x24 => .{ .what = .signal, .args = &.{S} },
        0x25 => .{ .what = .wait, .args = &.{ S, T } },
        0x26 => .{ .what = .reset, .args = &.{S} },
        0x27 => .{ .what = .release, .args = &.{S} },
        0x28 => .{ .what = .from_bcd, .args = &.{ T, G } },
        0x29 => .{ .what = .to_bcd, .args = &.{ T, G } },
        0x2A => .{ .what = .unload, .args = &.{S} },
        0x30 => .{ .what = .revision },
        0x31 => .{ .what = .debug },
        0x32 => .{ .what = .fatal, .args = &.{ B, .dword, T } },
        0x33 => .{ .what = .timer },
        0x80 => .{ .what = .region, .args = &.{ N, B, T, T } },
        0x81 => .{ .what = .field, .args = &.{ P, N, B } },
        0x82 => .{ .what = .device, .args = &.{ P, N } },
        0x83 => .{ .what = .processor, .args = &.{ P, N, B, .dword, B } },
        0x84 => .{ .what = .power, .args = &.{ P, N, B, .word } },
        0x85 => .{ .what = .thermal, .args = &.{ P, N } },
        0x86 => .{ .what = .index_field, .args = &.{ P, N, N, B } },
        0x87 => .{ .what = .bank_field, .args = &.{ P, N, N, T, B } },
        0x88 => .{ .what = .table_region, .args = &.{ N, T, T, T } },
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

const VALUES: [7]Arg = @splat(.term);
pub fn call(arguments: usize) Op {
    return .{ .what = .call, .args = VALUES[0..arguments] };
}
pub const OSI: Op = .{ .what = .osi, .args = &.{T} };
