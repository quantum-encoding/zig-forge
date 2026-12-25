//! The binary encoding of messages, both ways, driven by `T._pb`.

const std = @import("std");
const wire = @import("wire.zig");
const schema = @import("schema.zig");
const builder = @import("builder.zig");

const Allocator = std.mem.Allocator;
const Cursor = wire.Cursor;
const Field = schema.Field;
const Kind = schema.Kind;

pub const DecodeError = wire.Error || builder.Error || error{ MissingRequired, InvalidUtf8 };

pub const DecodeOptions = struct {
    /// Messages and groups inside one another.
    max_depth: u16 = 100,
    /// Octets allocated for one message in all. Two octets of input can stand for a message
    /// whose struct takes kilobytes, so a limit on the input is not enough.
    max_memory: usize = 64 << 20,
    /// `borrow`: strings and bytes point into the input, which must then outlive the message.
    strings: enum { copy, borrow } = .copy,
    /// Keep fields that the schema does not have, to be written again. Extensions are among them.
    keep_unknown: bool = true,
    /// Refuse a message without its required fields (proto2).
    check_required: bool = true,
    /// `X.known` of generated extensions. What arrives for them is checked as a field would
    /// be; others are only looked at by `X.get`.
    extensions: []const KnownExtension = &.{},
};

pub const KnownExtension = struct {
    extendee: []const u8,
    number: u32,
    /// `bytes` is one whole field.
    check: *const fn (mem: *builder.Builder, bytes: []const u8, options: DecodeOptions) DecodeError!void,
};

/// `arena` is not told what to free: pass an arena, also because after an error what was
/// allocated so far is still there.
pub fn decode(comptime T: type, arena: Allocator, bytes: []const u8, options: DecodeOptions) DecodeError!T {
    var mem: builder.Builder = .{ .arena = arena, .left = options.max_memory };
    return decodeFrom(T, &mem, bytes, options);
}

/// With a budget that goes on after this message; `max_memory` is not looked at.
pub fn decodeFrom(comptime T: type, mem: *builder.Builder, bytes: []const u8, options: DecodeOptions) DecodeError!T {
    var d: Decoder = .{ .mem = mem, .options = options };
    var msg: T = .{};
    var in: Cursor = .{ .buf = bytes };
    try d.message(T, &msg, &in, 0);
    builder.finish(T, &msg, .{ .check_required = options.check_required }) catch |err| switch (err) {
        error.MissingRequired => return error.MissingRequired,
        error.DuplicateKey => unreachable, // only with reject_duplicates
    };
    return msg;
}

const Decoder = struct {
    mem: *builder.Builder,
    options: DecodeOptions,
    depth: u16 = 0,

    fn message(d: *Decoder, comptime T: type, msg: *T, in: *Cursor, group: u32) DecodeError!void {
        const count = T._pb.fields.len;
        if (d.depth >= d.options.max_depth) return error.TooDeep;
        d.depth += 1;
        defer d.depth -= 1;
        while (true) {
            if (in.atEnd()) return if (group == 0) {} else error.Truncated;
            const start = in.pos;
            const tag = try in.tag();
            if (tag.wire == .egroup) return if (tag.number == group) {} else error.UnexpectedEndGroup;
            if (T._pb.message_set) {
                if (tag.number == 1 and tag.wire == .sgroup) {
                    try d.messageSetItem(T, msg, in);
                    continue;
                }
            }
            if (count > 0) {
                const known = switch (schema.indexOf(T, tag.number)) {
                    inline 0...count - 1 => |i| try d.field(T, T._pb.fields[i], msg, in, tag),
                    else => false,
                };
                if (known) continue;
            }
            try in.skip(tag, d.options.max_depth - d.depth);
            try d.unknown(T, msg, in.buf[start..in.pos]);
            try d.checkExtension(T, tag.number, in.buf[start..in.pos]);
        }
    }

    fn checkExtension(d: *Decoder, comptime T: type, number: u32, bytes: []const u8) DecodeError!void {
        for (d.options.extensions) |x| {
            if (x.number != number or !std.mem.eql(u8, x.extendee, T._pb.name)) continue;
            var o = d.options;
            o.max_depth -= d.depth;
            o.strings = .borrow;
            return x.check(d.mem, bytes, o);
        }
    }

    fn unknown(d: *Decoder, comptime T: type, msg: *T, bytes: []const u8) DecodeError!void {
        if (!d.options.keep_unknown) return;
        @memcpy(try d.mem.extend(u8, &msg._unknown, bytes.len), bytes);
    }

    fn unknownVarint(d: *Decoder, comptime T: type, msg: *T, number: u32, value: u64) DecodeError!void {
        var buf: [15]u8 = undefined;
        try d.unknown(T, msg, wire.putHead(&buf, number, .varint, value));
    }

    /// `group 1 { type_id = 2; message = 3 }` becomes an ordinary extension field.
    fn messageSetItem(d: *Decoder, comptime T: type, msg: *T, in: *Cursor) DecodeError!void {
        var id: ?u32 = null;
        var content: ?[]const u8 = null;
        while (true) {
            const tag = try in.tag();
            if (tag.wire == .egroup) {
                if (tag.number != 1) return error.UnexpectedEndGroup;
                break;
            }
            if (tag.number == 2 and tag.wire == .varint) {
                const v: u32 = @truncate(try in.varint());
                if (id == null and v > 0 and v <= wire.max_field_number) id = v;
            } else if (tag.number == 3 and tag.wire == .len) {
                const c = try in.range();
                if (content == null) content = c;
            } else try in.skip(tag, d.options.max_depth - d.depth);
        }
        const number = id orelse return;
        const bytes = content orelse return;
        var buf: [15]u8 = undefined;
        const head = wire.putHead(&buf, number, .len, bytes.len);
        const whole = try d.mem.alloc(u8, head.len + bytes.len);
        @memcpy(whole[0..head.len], head);
        @memcpy(whole[head.len..], bytes);
        try d.unknown(T, msg, whole);
        try d.checkExtension(T, number, whole);
    }

    /// False: not a value of this field (another wire type), so it is an unknown one.
    noinline fn field(d: *Decoder, comptime T: type, comptime f: Field, msg: *T, in: *Cursor, tag: wire.Tag) DecodeError!bool {
        const E = schema.Element(T, f);
        const want = comptime f.kind.wireType();
        if (f.card == .map) {
            if (tag.wire != .len) return false;
            try d.mapEntry(T, f, msg, try in.range());
            return true;
        }
        if (f.card == .repeated and comptime f.kind.packable()) {
            if (tag.wire == .len) {
                try d.packedValues(T, f, msg, try in.range());
                return true;
            }
        }
        if (tag.wire != want) return false;

        if (comptime f.kind.isMessage()) {
            const target: *E = if (f.oneof) |o| blk: {
                const slot = &@field(msg, o);
                if (slot.*) |u| {
                    if (u == @field(std.meta.Tag(@TypeOf(u)), f.name)) break :blk @constCast(@field(u, f.name));
                }
                const new = try d.mem.create(E);
                slot.* = @unionInit(@typeInfo(@TypeOf(slot.*)).optional.child, f.name, new);
                break :blk new;
            } else if (f.card == .repeated) blk: {
                const new = &(try d.mem.extend(E, &@field(msg, f.name), 1))[0];
                new.* = .{};
                break :blk new;
            } else blk: {
                const slot = &@field(msg, f.name);
                if (slot.*) |p| break :blk @constCast(p);
                const new = try d.mem.create(E);
                slot.* = new;
                break :blk new;
            };
            if (f.kind == .group) {
                try d.message(E, target, in, f.number);
            } else {
                var sub: Cursor = .{ .buf = try in.range() };
                try d.message(E, target, &sub, 0);
            }
            return true;
        }

        const v = try d.readValue(E, f.kind, f.utf8, in);
        if (f.kind == .@"enum" and E._pb.closed) {
            const n = @intFromEnum(v);
            if (!schema.enumHas(E, n)) {
                try d.unknownVarint(T, msg, f.number, @bitCast(@as(i64, n)));
                return true;
            }
        }
        if (f.oneof) |o| {
            const slot = &@field(msg, o);
            slot.* = @unionInit(@typeInfo(@TypeOf(slot.*)).optional.child, f.name, v);
        } else if (f.card == .repeated) {
            try d.mem.append(E, &@field(msg, f.name), v);
        } else @field(msg, f.name) = v;
        return true;
    }

    fn packedValues(d: *Decoder, comptime T: type, comptime f: Field, msg: *T, bytes: []const u8) DecodeError!void {
        const E = schema.Element(T, f);
        const slot = &@field(msg, f.name);
        var in: Cursor = .{ .buf = bytes };
        if (f.kind == .@"enum" and E._pb.closed) {
            while (!in.atEnd()) {
                const v = try d.readValue(E, f.kind, false, &in);
                const n = @intFromEnum(v);
                if (schema.enumHas(E, n)) try d.mem.append(E, slot, v) else try d.unknownVarint(T, msg, f.number, @bitCast(@as(i64, n)));
            }
            return;
        }
        // The number of values is known before any is stored.
        const n = switch (comptime f.kind.wireType()) {
            .i64 => if (bytes.len % 8 == 0) bytes.len / 8 else return error.Truncated,
            .i32 => if (bytes.len % 4 == 0) bytes.len / 4 else return error.Truncated,
            else => blk: {
                var ends: usize = 0;
                for (bytes) |octet| ends += @intFromBool(octet < 0x80);
                if (bytes.len > 0 and bytes[bytes.len - 1] >= 0x80) return error.Truncated;
                break :blk ends;
            },
        };
        for (try d.mem.extend(E, slot, n)) |*to| to.* = try d.readValue(E, f.kind, false, &in);
    }

    fn mapEntry(d: *Decoder, comptime T: type, comptime f: Field, msg: *T, bytes: []const u8) DecodeError!void {
        const M = @FieldType(T, f.name);
        if (d.depth >= d.options.max_depth) return error.TooDeep;
        d.depth += 1;
        defer d.depth -= 1;
        var key: M.Key = if (M.Key == []const u8) "" else std.mem.zeroes(M.Key);
        var val: M.Value = if (comptime f.kind.isMessage()) .{} else zero(M.Value);
        var in: Cursor = .{ .buf = bytes };
        while (!in.atEnd()) {
            const tag = try in.tag();
            if (tag.number == 1 and tag.wire == comptime f.key.wireType()) {
                key = try d.readValue(M.Key, f.key, f.utf8, &in);
            } else if (tag.number == 2 and tag.wire == comptime f.kind.wireType()) {
                if (comptime f.kind.isMessage()) {
                    if (f.kind == .group) {
                        try d.message(M.Value, &val, &in, 2);
                    } else {
                        var sub: Cursor = .{ .buf = try in.range() };
                        try d.message(M.Value, &val, &sub, 0);
                    }
                } else val = try d.readValue(M.Value, f.kind, f.utf8, &in);
            } else try in.skip(tag, d.options.max_depth - d.depth);
        }
        if (f.kind == .@"enum" and M.Value._pb.closed) {
            // The entry as a whole is what this schema does not know.
            if (!schema.enumHas(M.Value, @intFromEnum(val))) {
                var buf: [15]u8 = undefined;
                try d.unknown(T, msg, wire.putHead(&buf, f.number, .len, bytes.len));
                return d.unknown(T, msg, bytes);
            }
        }
        const slot = &@field(msg, f.name);
        try d.mem.append(M.Entry, &slot.entries, .{ .key = key, .value = val });
    }

    fn readValue(d: *Decoder, comptime E: type, comptime kind: Kind, comptime utf8: bool, in: *Cursor) DecodeError!E {
        switch (kind) {
            .double, .float => return @bitCast(try in.fixed(if (kind == .double) u64 else u32)),
            .fixed64, .fixed32 => return in.fixed(E),
            .sfixed64, .sfixed32 => return in.fixed(E),
            .int64 => return @bitCast(try in.varint()),
            .uint64 => return in.varint(),
            .int32 => return @bitCast(@as(u32, @truncate(try in.varint()))),
            .uint32 => return @truncate(try in.varint()),
            .sint64 => return wire.unzigzag(try in.varint()),
            .sint32 => return @intCast(wire.unzigzag(@as(u32, @truncate(try in.varint())))),
            .bool => return try in.varint() != 0,
            .@"enum" => return @enumFromInt(@as(i32, @bitCast(@as(u32, @truncate(try in.varint()))))),
            .string, .bytes => {
                const s = try in.range();
                if (kind == .string and utf8 and !std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
                return switch (d.options.strings) {
                    .copy => d.mem.dupe(s),
                    .borrow => s,
                };
            },
            .message, .group => comptime unreachable,
        }
    }
};

/// The value that an unset scalar has: for an enum, its first name.
pub fn zero(comptime E: type) E {
    return switch (@typeInfo(E)) {
        .@"enum" => @enumFromInt(E._pb.values[0].number),
        .pointer => "",
        .bool => false,
        else => 0,
    };
}

pub const EncodeError = error{
    /// A string is not UTF-8 where the schema demands it.
    InvalidUtf8,
    /// A required field is null.
    MissingRequired,
    /// More than 100 messages inside one another: other implementations would refuse it.
    TooDeep,
    /// `_unknown` of a MessageSet is not made of fields.
    InvalidUnknown,
    NoSpaceLeft,
};

const max_encode_depth = 100;

/// The number of octets `encode` writes. This is where a message is checked.
pub fn encodedLen(msg: anytype) EncodeError!usize {
    return messageLen(@TypeOf(msg), &msg, 0);
}

/// Returns the part of `buf` that was written.
pub fn encode(msg: anytype, buf: []u8) EncodeError![]u8 {
    const n = try encodedLen(msg);
    if (n > buf.len) return error.NoSpaceLeft;
    var b: wire.Back = .init(buf[0..n]);
    try writeMessage(@TypeOf(msg), &msg, &b);
    std.debug.assert(b.pos == 0);
    return buf[0..n];
}

pub fn encodeAlloc(gpa: Allocator, msg: anytype) (EncodeError || Allocator.Error)![]u8 {
    const buf = try gpa.alloc(u8, try encodedLen(msg));
    errdefer gpa.free(buf);
    return encode(msg, buf);
}

/// Whether a field without presence is to be written. Negative zero is not zero.
pub fn isSet(comptime kind: Kind, v: anytype) bool {
    return switch (kind) {
        .double => @as(u64, @bitCast(v)) != 0,
        .float => @as(u32, @bitCast(v)) != 0,
        .string, .bytes => v.len != 0,
        .bool => v,
        .@"enum" => @intFromEnum(v) != 0,
        .message, .group => comptime unreachable,
        else => v != 0,
    };
}

fn asVarint(comptime kind: Kind, v: anytype) u64 {
    return switch (kind) {
        .int64, .int32 => @bitCast(@as(i64, v)),
        .uint64, .uint32 => v,
        .sint64, .sint32 => wire.zigzag(v),
        .bool => @intFromBool(v),
        .@"enum" => @bitCast(@as(i64, @intFromEnum(v))),
        else => comptime unreachable,
    };
}

fn valueLen(comptime kind: Kind, comptime utf8: bool, number: u32, v: anytype, depth: usize) EncodeError!usize {
    switch (kind) {
        .string, .bytes => {
            if (kind == .string and utf8 and !std.unicode.utf8ValidateSlice(v)) return error.InvalidUtf8;
            return wire.varintLen(v.len) + v.len;
        },
        .message => {
            const n = try messageLen(@TypeOf(v.*), v, depth + 1);
            return wire.varintLen(n) + n;
        },
        // The caller counts one tag; the end needs another.
        .group => return try messageLen(@TypeOf(v.*), v, depth + 1) + wire.tagLen(number),
        else => return switch (comptime kind.wireType()) {
            .i64 => 8,
            .i32 => 4,
            else => wire.varintLen(asVarint(kind, v)),
        },
    }
}

fn messageLen(comptime T: type, msg: *const T, depth: usize) EncodeError!usize {
    if (depth >= max_encode_depth) return error.TooDeep;
    var n: usize = 0;
    inline for (T._pb.fields) |f| n += try fieldLen(T, f, msg, depth);
    return n + if (T._pb.message_set) try messageSetLen(msg._unknown) else msg._unknown.len;
}

noinline fn fieldLen(comptime T: type, comptime f: Field, msg: *const T, depth: usize) EncodeError!usize {
    const tag = comptime wire.tagLen(f.number);
    if (f.oneof) |o| {
        const u = @field(msg, o) orelse return 0;
        if (u != @field(std.meta.Tag(@TypeOf(u)), f.name)) return 0;
        return tag + try valueLen(f.kind, f.utf8, f.number, @field(u, f.name), depth);
    }
    const slot = &@field(msg, f.name);
    switch (f.card) {
        .implicit => return if (isSet(f.kind, slot.*)) tag + try valueLen(f.kind, f.utf8, f.number, slot.*, depth) else 0,
        .explicit, .required => {
            const v = slot.* orelse return if (f.card == .required) error.MissingRequired else 0;
            return tag + try valueLen(f.kind, f.utf8, f.number, v, depth);
        },
        .repeated => {
            if (slot.len == 0) return 0;
            var n: usize = 0;
            if (f.is_packed) {
                for (slot.*) |v| n += try valueLen(f.kind, f.utf8, f.number, v, depth);
                return tag + wire.varintLen(n) + n;
            }
            for (slot.*) |*v| n += tag + try valueLen(f.kind, f.utf8, f.number, if (comptime f.kind.isMessage()) v else v.*, depth);
            return n;
        },
        .map => {
            var n: usize = 0;
            for (slot.entries) |*e| {
                const entry = try entryLen(f, e, depth);
                n += tag + wire.varintLen(entry) + entry;
            }
            return n;
        },
    }
}

/// Key and value are always both written.
fn entryLen(comptime f: Field, e: anytype, depth: usize) EncodeError!usize {
    if (depth + 1 >= max_encode_depth) return error.TooDeep;
    return 2 + try valueLen(f.key, f.utf8, 1, e.key, depth) +
        try valueLen(f.kind, f.utf8, 2, if (comptime f.kind.isMessage()) &e.value else e.value, depth + 1);
}

fn writeValue(comptime kind: Kind, number: u32, v: anytype, b: *wire.Back) EncodeError!void {
    switch (kind) {
        .string, .bytes => {
            try b.bytes(v);
            try b.varint(v.len);
        },
        .message => {
            const end = b.pos;
            try writeMessage(@TypeOf(v.*), v, b);
            try b.varint(end - b.pos);
        },
        .group => {
            try b.tag(number, .egroup);
            try writeMessage(@TypeOf(v.*), v, b);
        },
        else => switch (comptime kind.wireType()) {
            .i64 => try b.fixed(u64, @bitCast(v)),
            .i32 => try b.fixed(u32, @bitCast(v)),
            else => try b.varint(asVarint(kind, v)),
        },
    }
}

fn writeMessage(comptime T: type, msg: *const T, b: *wire.Back) EncodeError!void {
    if (T._pb.message_set) try writeMessageSet(msg._unknown, b) else try b.bytes(msg._unknown);
    comptime var i = T._pb.fields.len;
    inline while (i > 0) {
        i -= 1;
        try writeField(T, T._pb.fields[i], msg, b);
    }
}

noinline fn writeField(comptime T: type, comptime f: Field, msg: *const T, b: *wire.Back) EncodeError!void {
    const wt = comptime f.kind.wireType();
    if (f.oneof) |o| {
        const u = @field(msg, o) orelse return;
        if (u != @field(std.meta.Tag(@TypeOf(u)), f.name)) return;
        try writeValue(f.kind, f.number, @field(u, f.name), b);
        return b.tag(f.number, wt);
    }
    const slot = &@field(msg, f.name);
    switch (f.card) {
        .implicit => {
            if (!isSet(f.kind, slot.*)) return;
            try writeValue(f.kind, f.number, slot.*, b);
            try b.tag(f.number, wt);
        },
        .explicit, .required => {
            try writeValue(f.kind, f.number, slot.* orelse return, b);
            try b.tag(f.number, wt);
        },
        .repeated => {
            const items = slot.*;
            if (items.len == 0) return;
            const end = b.pos;
            var i = items.len;
            while (i > 0) {
                i -= 1;
                try writeValue(f.kind, f.number, if (comptime f.kind.isMessage()) &items[i] else items[i], b);
                if (!f.is_packed) try b.tag(f.number, wt);
            }
            if (f.is_packed) {
                try b.varint(end - b.pos);
                try b.tag(f.number, .len);
            }
        },
        .map => {
            var i = slot.entries.len;
            while (i > 0) {
                i -= 1;
                const e = &slot.entries[i];
                const end = b.pos;
                try writeValue(f.kind, 2, if (comptime f.kind.isMessage()) &e.value else e.value, b);
                try b.tag(2, wt);
                try writeValue(f.key, 1, e.key, b);
                try b.tag(1, comptime f.key.wireType());
                try b.varint(end - b.pos);
                try b.tag(f.number, .len);
            }
        },
    }
}

const SetItem = struct {
    /// Whole field as it lies in `_unknown`.
    raw: []const u8,
    id: u32,
    /// Null: not an extension of a MessageSet, written as it is.
    content: ?[]const u8,

    fn next(in: *Cursor) EncodeError!?SetItem {
        if (in.atEnd()) return null;
        const start = in.pos;
        const tag = in.tag() catch return error.InvalidUnknown;
        var content: ?[]const u8 = null;
        if (tag.wire == .len) {
            content = in.range() catch return error.InvalidUnknown;
        } else in.skip(tag, max_encode_depth) catch return error.InvalidUnknown;
        return .{ .raw = in.buf[start..in.pos], .id = tag.number, .content = content };
    }

    fn len(item: SetItem) usize {
        const c = item.content orelse return item.raw.len;
        // Start, end, and the tags of type_id and message.
        return 4 + wire.varintLen(item.id) + wire.varintLen(c.len) + c.len;
    }
};

fn messageSetLen(unknown: []const u8) EncodeError!usize {
    var in: Cursor = .{ .buf = unknown };
    var n: usize = 0;
    while (try SetItem.next(&in)) |item| n += item.len();
    return n;
}

fn writeMessageSet(unknown: []const u8, b: *wire.Back) EncodeError!void {
    const n = try messageSetLen(unknown);
    if (n > b.pos) return error.NoSpaceLeft;
    b.pos -= n;
    var at = b.pos;
    var in: Cursor = .{ .buf = unknown };
    while (try SetItem.next(&in)) |item| {
        // Each item is written from its own end; its place is known from the lengths before it.
        var one: wire.Back = .init(b.buf[at..][0..item.len()]);
        if (item.content) |c| {
            try one.tag(1, .egroup);
            try one.bytes(c);
            try one.varint(c.len);
            try one.tag(3, .len);
            try one.varint(item.id);
            try one.tag(2, .varint);
            try one.tag(1, .sgroup);
        } else try one.bytes(item.raw);
        at += item.len();
    }
}
