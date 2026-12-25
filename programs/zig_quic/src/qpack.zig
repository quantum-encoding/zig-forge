//! QPACK (RFC 9204): field compression for HTTP/3. `Decoder` and `Encoder` each hold one
//! direction's dynamic table; the bytes of the encoder and decoder streams go in and out as
//! slices. The Huffman code is zig_http2's.
const std = @import("std");
const huffman = @import("huffman");
const static_table = @import("qpack_static.zig").table;

const Allocator = std.mem.Allocator;

pub const Field = struct {
    name: []const u8,
    value: []const u8,
    /// Never to be put in a compression table, here or further on (section 7.1.3).
    sensitive: bool = false,

    /// Section 3.2.1; also how SETTINGS_MAX_FIELD_SECTION_SIZE counts.
    pub fn size(f: Field) usize {
        return f.name.len + f.value.len + 32;
    }
};

/// Connection errors of section 6. OutOfMemory is ours.
pub const Error = error{
    QpackDecompressionFailed,
    QpackEncoderStreamError,
    QpackDecoderStreamError,
    OutOfMemory,
};

/// Internal: the input ends in the middle of an item.
const Short = error{Short};
const Malformed = error{Malformed};

// ---- primitives (section 4.1) ----

const Input = struct {
    buf: []const u8,
    pos: usize = 0,

    fn atEnd(in: *const Input) bool {
        return in.pos == in.buf.len;
    }

    fn peek(in: *const Input) Short!u8 {
        if (in.atEnd()) return error.Short;
        return in.buf[in.pos];
    }

    /// An integer whose first byte has `bits` bits for it (RFC 7541 section 5.1), up to 62 bits.
    fn int(in: *Input, comptime bits: u4) (Short || Malformed)!u64 {
        const mask: u8 = (1 << bits) - 1;
        const first = try in.peek() & mask;
        in.pos += 1;
        if (first < mask) return first;
        var v: u64 = mask;
        var shift: u6 = 0;
        while (true) {
            const b = try in.peek();
            in.pos += 1;
            // Nine continuation bytes reach 2^63; nothing valid is longer.
            if (shift > 56) return error.Malformed;
            v += @as(u64, b & 0x7f) << shift;
            if (v >= 1 << 62) return error.Malformed;
            if (b & 0x80 == 0) return v;
            shift += 7;
        }
    }

    const String = struct {
        huffman: bool,
        raw: []const u8,

        /// Decode onto the end of `out`, which may grow by at most `max` bytes.
        fn append(s: String, gpa: Allocator, out: *std.ArrayList(u8), max: usize) (Malformed || Allocator.Error)!void {
            if (!s.huffman) {
                if (s.raw.len > max) return error.Malformed;
                return out.appendSlice(gpa, s.raw);
            }
            // `encodedOver` keeps this allocation in proportion to `max`.
            const need = @min(huffman.maxDecodedLen(s.raw.len), max);
            try out.ensureUnusedCapacity(gpa, need);
            const got = huffman.decode(s.raw, out.unusedCapacitySlice()[0..need]) catch return error.Malformed;
            out.items.len += got.len;
        }
    };

    /// A string whose length has `bits` bits in the first byte, under a Huffman flag. Refuses
    /// one whose encoding alone shows it is over `max` bytes decoded, before waiting for it.
    fn string(in: *Input, comptime bits: u4, max: usize) (Short || Malformed)!String {
        const flag = try in.peek() & (@as(u8, 1) << bits) != 0;
        const len = try in.int(bits);
        // The longest Huffman code is 30 bits, so n bytes decode to at least n * 8 / 30.
        const least = if (flag) (len *| 8) / 30 else len;
        if (least > max) return error.Malformed;
        if (len > in.buf.len - in.pos) return error.Short;
        const n: usize = @intCast(len);
        defer in.pos += n;
        return .{ .huffman = flag, .raw = in.buf[in.pos..][0..n] };
    }
};

fn putInt(gpa: Allocator, out: *std.ArrayList(u8), comptime bits: u4, pattern: u8, v: u64) Allocator.Error!void {
    const mask: u8 = (1 << bits) - 1;
    if (v < mask) return out.append(gpa, pattern | @as(u8, @intCast(v)));
    try out.append(gpa, pattern | mask);
    var rest = v - mask;
    while (rest >= 0x80) : (rest >>= 7) try out.append(gpa, @as(u8, @truncate(rest)) | 0x80);
    try out.append(gpa, @intCast(rest));
}

/// Huffman-coded when that is shorter.
fn putString(gpa: Allocator, out: *std.ArrayList(u8), comptime bits: u4, pattern: u8, s: []const u8) Allocator.Error!void {
    const coded = huffman.encodedLen(s);
    if (coded >= s.len) {
        try putInt(gpa, out, bits, pattern, s.len);
        return out.appendSlice(gpa, s);
    }
    try putInt(gpa, out, bits, pattern | 1 << bits, coded);
    try out.ensureUnusedCapacity(gpa, coded);
    // Exactly `encodedLen` bytes, just reserved.
    const got = huffman.encode(s, out.unusedCapacitySlice()) catch return error.OutOfMemory;
    out.items.len += got.len;
}

// ---- the dynamic table (section 3.2) ----

const Entry = struct {
    /// Name then value.
    bytes: []u8,
    name_len: usize,
    /// Encoder only: field sections not yet acknowledged that refer to it.
    refs: u32 = 0,

    pub fn name(e: *const Entry) []const u8 {
        return e.bytes[0..e.name_len];
    }

    pub fn value(e: *const Entry) []const u8 {
        return e.bytes[e.name_len..];
    }

    fn size(e: *const Entry) usize {
        return e.bytes.len + 32;
    }
};

const Table = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// Entries before this one in `entries` are evicted.
    head: usize = 0,
    /// Inserts ever made: the absolute index of the next entry.
    inserted: u64 = 0,
    size: usize = 0,
    capacity: usize = 0,

    fn deinit(t: *Table, gpa: Allocator) void {
        for (t.live()) |e| gpa.free(e.bytes);
        t.entries.deinit(gpa);
    }

    fn live(t: *const Table) []Entry {
        return t.entries.items[t.head..];
    }

    fn oldest(t: *const Table) u64 {
        return t.inserted - t.live().len;
    }

    pub fn get(t: *const Table, absolute: u64) ?*Entry {
        if (absolute >= t.inserted or absolute < t.oldest()) return null;
        return &t.live()[@intCast(absolute - t.oldest())];
    }

    fn evictTo(t: *Table, gpa: Allocator, max: usize) void {
        while (t.size > max) {
            const e = &t.entries.items[t.head];
            t.size -= e.size();
            gpa.free(e.bytes);
            t.head += 1;
        }
        if (t.head > 64 and t.head * 2 > t.entries.items.len) {
            const n = t.live().len;
            std.mem.copyForwards(Entry, t.entries.items[0..n], t.live());
            t.entries.shrinkRetainingCapacity(n);
            t.head = 0;
        }
    }

    /// The caller has checked that it fits the capacity. `name` and `value` may point into an
    /// entry that this evicts.
    fn insert(t: *Table, gpa: Allocator, name: []const u8, value: []const u8) Allocator.Error!void {
        const bytes = try gpa.alloc(u8, name.len + value.len);
        errdefer gpa.free(bytes);
        @memcpy(bytes[0..name.len], name);
        @memcpy(bytes[name.len..], value);
        try t.entries.ensureUnusedCapacity(gpa, 1);
        t.evictTo(gpa, t.capacity - (bytes.len + 32));
        try t.entries.append(gpa, .{ .bytes = bytes, .name_len = name.len });
        t.size += bytes.len + 32;
        t.inserted += 1;
    }
};

// ---- decoder ----

/// Decoded fields and the memory they point into.
pub const Section = struct {
    fields: std.ArrayList(Field) = .empty,
    arena: std.heap.ArenaAllocator.State = .{},

    pub fn deinit(s: *Section, gpa: Allocator) void {
        s.fields.deinit(gpa);
        s.arena.promote(gpa).deinit();
        s.* = .{};
    }
};

pub const Decoder = struct {
    gpa: Allocator,
    table: Table = .{},
    /// SETTINGS_QPACK_MAX_TABLE_CAPACITY, as we announced it.
    max_capacity: usize,
    /// SETTINGS_MAX_FIELD_SECTION_SIZE, as we announced it.
    max_section: usize,
    /// The start of an encoder stream instruction whose end has not arrived.
    partial: std.ArrayList(u8) = .empty,
    /// Bytes to send on the decoder stream; the caller takes them out.
    out: std.ArrayList(u8) = .empty,
    /// Inserts the encoder has been told about.
    reported: u64 = 0,

    pub fn init(gpa: Allocator, max_capacity: usize, max_section: usize) Decoder {
        return .{ .gpa = gpa, .max_capacity = max_capacity, .max_section = max_section };
    }

    pub fn deinit(d: *Decoder) void {
        d.table.deinit(d.gpa);
        d.partial.deinit(d.gpa);
        d.out.deinit(d.gpa);
    }

    /// Bytes from the peer's encoder stream, cut anywhere.
    pub fn onEncoderStream(d: *Decoder, bytes: []const u8) Error!void {
        // `partial` stays small: a complete instruction is at most about 4 times the table's
        // capacity (`Input.string`), and complete ones are taken out at once.
        try d.partial.appendSlice(d.gpa, bytes);
        var in: Input = .{ .buf = d.partial.items };
        var done: usize = 0;
        while (!in.atEnd()) {
            d.instruction(&in) catch |e| switch (e) {
                error.Short => break,
                error.Malformed => return error.QpackEncoderStreamError,
                error.OutOfMemory => return error.OutOfMemory,
            };
            done = in.pos;
        }
        const left = d.partial.items.len - done;
        std.mem.copyForwards(u8, d.partial.items[0..left], d.partial.items[done..]);
        d.partial.shrinkRetainingCapacity(left);

        if (d.table.inserted > d.reported) {
            try putInt(d.gpa, &d.out, 6, 0x00, d.table.inserted - d.reported);
            d.reported = d.table.inserted;
        }
    }

    fn instruction(d: *Decoder, in: *Input) (Short || Malformed || Allocator.Error)!void {
        const t = &d.table;
        const first = try in.peek();
        if (first & 0xe0 == 0x20) {
            const capacity = try in.int(5);
            if (capacity > d.max_capacity) return error.Malformed;
            t.capacity = @intCast(capacity);
            t.evictTo(d.gpa, t.capacity);
        } else if (first & 0xe0 == 0x00) {
            const e = try d.relative(try in.int(5));
            try d.insert(e.name(), e.value());
        } else {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(d.gpa);
            var name: []const u8 = undefined;
            if (first & 0x80 != 0) {
                const index = try in.int(6);
                if (first & 0x40 != 0) {
                    if (index >= static_table.len) return error.Malformed;
                    name = static_table[@intCast(index)].name;
                } else name = (try d.relative(index)).name();
            } else {
                const s = try in.string(5, t.capacity);
                // Read the value's header first, so nothing is decoded until all of it is here.
                const value = try in.string(7, t.capacity);
                try s.append(d.gpa, &buf, t.capacity);
                const name_len = buf.items.len;
                try value.append(d.gpa, &buf, t.capacity);
                return d.insert(buf.items[0..name_len], buf.items[name_len..]);
            }
            const value = try in.string(7, t.capacity);
            try value.append(d.gpa, &buf, t.capacity);
            try d.insert(name, buf.items);
        }
    }

    /// An entry by the encoder stream's relative index: 0 is the newest.
    fn relative(d: *Decoder, index: u64) Malformed!*Entry {
        if (index >= d.table.inserted) return error.Malformed;
        return d.table.get(d.table.inserted - 1 - index) orelse error.Malformed;
    }

    fn insert(d: *Decoder, name: []const u8, value: []const u8) (Malformed || Allocator.Error)!void {
        if (name.len + value.len + 32 > d.table.capacity) return error.Malformed;
        try d.table.insert(d.gpa, name, value);
    }

    pub const DecodeResult = enum {
        done,
        /// Entries it needs have not arrived: try again after `onEncoderStream`.
        blocked,
    };

    /// Decode one encoded field section of `stream` into `out`, which must be empty. Fields
    /// adding up to more than `max_section` are refused.
    pub fn decode(d: *Decoder, stream: u64, bytes: []const u8, out: *Section) (Error || error{SectionTooLarge})!DecodeResult {
        return d.decodeInner(stream, bytes, out) catch |e| switch (e) {
            // A field section arrives whole, so one that ends early is as bad as any.
            error.Short, error.Malformed => error.QpackDecompressionFailed,
            error.OutOfMemory => error.OutOfMemory,
            error.SectionTooLarge => error.SectionTooLarge,
        };
    }

    fn decodeInner(d: *Decoder, stream: u64, bytes: []const u8, out: *Section) (Short || Malformed || Allocator.Error || error{SectionTooLarge})!DecodeResult {
        var in: Input = .{ .buf = bytes };
        const required = try d.requiredInsertCount(try in.int(8));
        const negative = try in.peek() & 0x80 != 0;
        const delta = try in.int(7);
        if (negative and required <= delta) return error.Malformed;
        const base = if (negative) required - delta - 1 else required + delta;
        if (required > d.table.inserted) return .blocked;

        var arena = out.arena.promote(d.gpa);
        defer out.arena = arena.state;
        const a = arena.allocator();
        var total: usize = 0;
        // The highest entry used must be exactly the one before `required` (section 2.2.1
        // makes a smaller one an error too, which a decoder MAY report).
        while (!in.atEnd()) {
            const f = try d.fieldLine(&in, a, base, required);
            total += f.size();
            if (total > d.max_section) return error.SectionTooLarge;
            try out.fields.append(d.gpa, f);
        }
        if (required > 0) {
            try putInt(d.gpa, &d.out, 7, 0x80, stream);
            // Acknowledges every insert up to it as well (section 2.1.4).
            d.reported = @max(d.reported, required);
        }
        return .done;
    }

    /// Section 4.5.1.1.
    fn requiredInsertCount(d: *const Decoder, encoded: u64) Malformed!u64 {
        if (encoded == 0) return 0;
        const max_entries: u64 = d.max_capacity / 32;
        const full = 2 * max_entries;
        if (encoded > full) return error.Malformed;
        const max_value = d.table.inserted + max_entries;
        const wrapped = max_value / full * full;
        var required = wrapped + encoded - 1;
        if (required > max_value) {
            if (required <= full) return error.Malformed;
            required -= full;
        }
        if (required == 0) return error.Malformed;
        return required;
    }

    fn fieldLine(d: *Decoder, in: *Input, a: Allocator, base: u64, required: u64) (Short || Malformed || Allocator.Error)!Field {
        const first = try in.peek();
        if (first & 0x80 != 0) {
            const index = try in.int(6);
            if (first & 0x40 != 0) return staticField(index);
            return d.copy(a, try d.belowBase(base, index, required));
        }
        if (first & 0xf0 == 0x10) return d.copy(a, try d.aboveBase(base, try in.int(4), required));

        var sensitive: bool = undefined;
        var name: []const u8 = undefined;
        if (first & 0xc0 == 0x40) {
            sensitive = first & 0x20 != 0;
            const index = try in.int(4);
            name = if (first & 0x10 != 0)
                (try staticField(index)).name
            else
                try a.dupe(u8, (try d.belowBase(base, index, required)).name());
        } else if (first & 0xe0 == 0x20) {
            sensitive = first & 0x10 != 0;
            name = try d.literal(a, try in.string(3, d.max_section));
        } else {
            sensitive = first & 0x08 != 0;
            name = try a.dupe(u8, (try d.aboveBase(base, try in.int(3), required)).name());
        }
        const value = try d.literal(a, try in.string(7, d.max_section));
        return .{ .name = name, .value = value, .sensitive = sensitive };
    }

    fn staticField(index: u64) Malformed!Field {
        if (index >= static_table.len) return error.Malformed;
        const e = static_table[@intCast(index)];
        return .{ .name = e.name, .value = e.value };
    }

    fn belowBase(d: *Decoder, base: u64, index: u64, required: u64) Malformed!*Entry {
        if (index >= base) return error.Malformed;
        return d.absolute(base - 1 - index, required);
    }

    fn aboveBase(d: *Decoder, base: u64, index: u64, required: u64) Malformed!*Entry {
        return d.absolute(base + index, required);
    }

    fn absolute(d: *Decoder, index: u64, required: u64) Malformed!*Entry {
        if (index >= required) return error.Malformed;
        return d.table.get(index) orelse error.Malformed;
    }

    /// Entries may be evicted while the fields are still in use.
    fn copy(d: *Decoder, a: Allocator, e: *const Entry) Allocator.Error!Field {
        _ = d;
        const bytes = try a.dupe(u8, e.bytes);
        return .{ .name = bytes[0..e.name_len], .value = bytes[e.name_len..] };
    }

    fn literal(d: *Decoder, a: Allocator, s: Input.String) (Malformed || Allocator.Error)![]const u8 {
        if (!s.huffman) return a.dupe(u8, s.raw);
        var list: std.ArrayList(u8) = .empty;
        // One byte over the limit is enough to refuse the section afterwards.
        try s.append(a, &list, d.max_section + 1);
        return list.items;
    }

    /// The application stopped reading `stream` before all its field sections were decoded.
    pub fn cancelStream(d: *Decoder, stream: u64) Allocator.Error!void {
        if (d.max_capacity == 0) return;
        try putInt(d.gpa, &d.out, 6, 0x40, stream);
    }
};

// ---- encoder ----

/// Field sections sent and not yet acknowledged; beyond this, new ones do not use the dynamic
/// table, so a peer that never acknowledges cannot make us remember more.
const max_outstanding = 1024;

pub const Encoder = struct {
    gpa: Allocator,
    table: Table = .{},
    /// The peer's SETTINGS_QPACK_MAX_TABLE_CAPACITY; 0 until its SETTINGS arrive.
    peer_max: usize = 0,
    /// Refer to entries the peer may not have yet. `encode` then risks blocking the stream,
    /// which the peer must have allowed (SETTINGS_QPACK_BLOCKED_STREAMS).
    may_block: bool = false,
    /// Bytes to send on the encoder stream; the caller takes them out.
    out: std.ArrayList(u8) = .empty,
    /// Inserts the peer has confirmed (section 2.1.4).
    known_received: u64 = 0,
    outstanding: std.ArrayList(Sent) = .empty,
    partial: [10]u8 = undefined,
    partial_len: usize = 0,

    /// References of one field section: entries [from, to), with each used one counted.
    const Sent = struct { stream: u64, required: u64, used: std.ArrayList(u64) };

    pub fn init(gpa: Allocator) Encoder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(e: *Encoder) void {
        e.table.deinit(e.gpa);
        e.out.deinit(e.gpa);
        for (e.outstanding.items) |*s| s.used.deinit(e.gpa);
        e.outstanding.deinit(e.gpa);
    }

    /// Use a table of `capacity` bytes, at most what the peer allows.
    pub fn setCapacity(e: *Encoder, capacity: usize, peer_max: usize) Allocator.Error!void {
        std.debug.assert(e.table.inserted == 0 and capacity <= peer_max);
        e.peer_max = peer_max;
        e.table.capacity = capacity;
        try putInt(e.gpa, &e.out, 5, 0x20, capacity);
    }

    /// Whether `size` more bytes fit once entries nobody needs are evicted (section 2.1.1).
    fn canInsert(e: *const Encoder, size: usize) bool {
        const t = &e.table;
        if (size > t.capacity) return false;
        var free = t.capacity - t.size;
        for (t.live(), t.oldest()..) |*x, index| {
            if (free >= size) return true;
            if (x.refs > 0 or index >= e.known_received) return false;
            free += x.size();
        }
        return free >= size;
    }

    /// Insert a field if there is room. The name is taken from a table when it is in one.
    pub fn insert(e: *Encoder, name: []const u8, value: []const u8) Allocator.Error!bool {
        if (!e.canInsert(name.len + value.len + 32)) return false;
        const t = &e.table;
        if (findStatic(name, null)) |i| {
            try putInt(e.gpa, &e.out, 6, 0xc0, i);
        } else if (e.find(name, null, t.inserted)) |i| {
            try putInt(e.gpa, &e.out, 6, 0x80, t.inserted - 1 - i);
        } else {
            try putString(e.gpa, &e.out, 5, 0x40, name);
        }
        try putString(e.gpa, &e.out, 7, 0, value);
        try t.insert(e.gpa, name, value);
        return true;
    }

    /// Insert a copy of an entry that is about to be evicted (section 4.3.4).
    pub fn duplicate(e: *Encoder, absolute: u64) Allocator.Error!bool {
        const x = e.table.get(absolute) orelse return false;
        if (!e.canInsert(x.size())) return false;
        try putInt(e.gpa, &e.out, 5, 0x00, e.table.inserted - 1 - absolute);
        try e.table.insert(e.gpa, x.name(), x.value());
        return true;
    }

    fn findStatic(name: []const u8, value: ?[]const u8) ?usize {
        for (static_table, 0..) |s, i| {
            if (std.mem.eql(u8, s.name, name) and (value == null or std.mem.eql(u8, s.value, value.?))) return i;
        }
        return null;
    }

    /// The newest entry below `limit` with this name, and this value unless null.
    fn find(e: *const Encoder, name: []const u8, value: ?[]const u8, limit: u64) ?u64 {
        const t = &e.table;
        var i = @min(limit, t.inserted);
        while (i > t.oldest()) {
            i -= 1;
            const x = t.get(i).?;
            if (std.mem.eql(u8, x.name(), name) and (value == null or std.mem.eql(u8, x.value(), value.?))) return i;
        }
        return null;
    }

    /// Append the encoded field section for `fields` on `stream` to `out`. May add to the
    /// encoder stream, whose bytes must be sent first or together.
    pub fn encode(e: *Encoder, stream: u64, fields: []const Field, out: *std.ArrayList(u8)) Allocator.Error!void {
        const gpa = e.gpa;
        const t = &e.table;
        var lines: std.ArrayList(u8) = .empty;
        defer lines.deinit(gpa);
        var used: std.ArrayList(u64) = .empty;
        errdefer {
            for (used.items) |i| t.get(i).?.refs -= 1;
            used.deinit(gpa);
        }
        const dynamic = t.capacity > 0 and e.outstanding.items.len < max_outstanding;
        const base = t.inserted;
        var required: u64 = 0;
        for (fields) |f| {
            if (!f.sensitive) {
                if (findStatic(f.name, f.value)) |i| {
                    try putInt(gpa, &lines, 6, 0xc0, i);
                    continue;
                }
                if (dynamic) {
                    var found = e.find(f.name, f.value, t.inserted);
                    if (found == null and worthIndexing(f) and try e.insert(f.name, f.value)) found = t.inserted - 1;
                    if (found) |i| if (i < e.known_received or e.may_block) {
                        try used.append(gpa, i);
                        t.get(i).?.refs += 1;
                        required = @max(required, i + 1);
                        if (i < base) {
                            try putInt(gpa, &lines, 6, 0x80, base - 1 - i);
                        } else {
                            try putInt(gpa, &lines, 4, 0x10, i - base);
                        }
                        continue;
                    };
                }
            }
            const never: u8 = if (f.sensitive) 1 else 0;
            if (findStatic(f.name, null)) |i| {
                try putInt(gpa, &lines, 4, 0x50 | never << 5, i);
            } else {
                try putString(gpa, &lines, 3, 0x20 | never << 4, f.name);
            }
            try putString(gpa, &lines, 7, 0, f.value);
        }

        if (required == 0) {
            try out.appendSlice(gpa, &.{ 0, 0 });
            used.deinit(gpa);
        } else {
            const full = 2 * (e.peer_max / 32);
            try putInt(gpa, out, 8, 0, required % full + 1);
            if (base >= required) {
                try putInt(gpa, out, 7, 0, base - required);
            } else {
                try putInt(gpa, out, 7, 0x80, required - base - 1);
            }
            try e.outstanding.append(gpa, .{ .stream = stream, .required = required, .used = used });
        }
        used = .empty;
        try out.appendSlice(gpa, lines.items);
    }

    /// Values that hardly repeat would only push useful entries out.
    fn worthIndexing(f: Field) bool {
        for ([_][]const u8{ ":path", "content-length", "date", "etag", "last-modified", "location", "age", "range", "if-none-match", "if-modified-since" }) |n| {
            if (std.mem.eql(u8, f.name, n)) return false;
        }
        return true;
    }

    /// Bytes from the peer's decoder stream, cut anywhere.
    pub fn onDecoderStream(e: *Encoder, bytes: []const u8) Error!void {
        for (bytes) |b| {
            // Instructions are single integers: collect one at a time.
            if (e.partial_len == e.partial.len) return error.QpackDecoderStreamError;
            e.partial[e.partial_len] = b;
            e.partial_len += 1;
            var in: Input = .{ .buf = e.partial[0..e.partial_len] };
            e.instruction(&in) catch |err| switch (err) {
                error.Short => continue,
                error.Malformed => return error.QpackDecoderStreamError,
            };
            e.partial_len = 0;
        }
    }

    fn instruction(e: *Encoder, in: *Input) (Short || Malformed)!void {
        const first = try in.peek();
        if (first & 0x80 != 0) {
            const stream = try in.int(7);
            // The oldest one of that stream (section 4.4.1).
            const i = for (e.outstanding.items, 0..) |s, i| {
                if (s.stream == stream) break i;
            } else return error.Malformed;
            e.known_received = @max(e.known_received, e.outstanding.items[i].required);
            e.release(i);
        } else if (first & 0x40 != 0) {
            const stream = try in.int(6);
            var i: usize = 0;
            while (i < e.outstanding.items.len) {
                if (e.outstanding.items[i].stream == stream) e.release(i) else i += 1;
            }
        } else {
            const more = try in.int(6);
            if (more == 0 or more > e.table.inserted - e.known_received) return error.Malformed;
            e.known_received += more;
        }
    }

    fn release(e: *Encoder, i: usize) void {
        var s = e.outstanding.orderedRemove(i);
        // Entries with references are never evicted, so they are all still there.
        for (s.used.items) |index| e.table.get(index).?.refs -= 1;
        s.used.deinit(e.gpa);
    }
};
