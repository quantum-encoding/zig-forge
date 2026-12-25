//! HPACK, RFC 7541: a decoder and an encoder, each with a bounded dynamic table.
//!
//! Every allocation is made in `init` and its size comes from the caller's limits, so nothing
//! a peer sends makes this file allocate. What a block may expand to is bounded by the
//! `FieldList` it writes to (the defence against HPACK bombs: one-byte references to a large
//! table entry). Past that the table is still kept up to date, and what that copies is bounded
//! too, so the decoder's work is linear in the block and the list limit together.

const std = @import("std");
const huffman = @import("huffman");
const static_table = @import("static_table.zig");

const Allocator = std.mem.Allocator;

/// RFC 7541 §4.1: what an entry costs on top of its octets. RFC 9113 §6.5.2 measures the
/// header list the same way.
pub const entry_overhead = 32;

/// SETTINGS_HEADER_TABLE_SIZE before any SETTINGS frame (RFC 9113 §6.5.2).
pub const default_table_size = 4096;

pub const Indexing = enum {
    /// The encoder decides: index what is likely to repeat, never index credentials.
    auto,
    /// Literal without indexing (RFC 7541 §6.2.2).
    without,
    /// Literal never indexed (§6.2.3): intermediaries must keep it a literal too.
    never,
};

pub const Field = struct {
    name: []const u8,
    value: []const u8,
    /// Set by the decoder to `.never` for a never-indexed literal, otherwise `.auto`.
    indexing: Indexing = .auto,
};

// ---------------------------------------------------------------------------------------------
// Integers, RFC 7541 §5.1

/// Continuation octets read before giving up; five hold any u32. Without a cap, `ff 80 80 80…`
/// is an integer of any length.
const max_continuation = 5;

pub const IntError = error{ Truncated, IntegerTooLarge };

/// Read an integer whose first octet, at `pos`, holds `prefix` (1..8) of its bits.
pub fn readInt(bytes: []const u8, pos: *usize, prefix: u4) IntError!u32 {
    if (pos.* >= bytes.len) return error.Truncated;
    const max: u32 = (@as(u32, 1) << prefix) - 1;
    const first = bytes[pos.*] & max;
    pos.* += 1;
    if (first < max) return first;
    var value: u64 = max;
    for (0..max_continuation) |i| {
        if (pos.* >= bytes.len) return error.Truncated;
        const b = bytes[pos.*];
        pos.* += 1;
        value += @as(u64, b & 0x7f) << @intCast(7 * i);
        if (b & 0x80 == 0) return std.math.cast(u32, value) orelse error.IntegerTooLarge;
    }
    return error.IntegerTooLarge;
}

/// The most octets `writeInt` writes.
const max_int_len = 1 + max_continuation;

/// Write `value` with `flags` in the bits above the prefix. `out` must hold `max_int_len`.
pub fn writeInt(out: []u8, flags: u8, prefix: u4, value: u32) usize {
    const max: u32 = (@as(u32, 1) << prefix) - 1;
    if (value < max) {
        out[0] = flags | @as(u8, @intCast(value));
        return 1;
    }
    out[0] = flags | @as(u8, @intCast(max));
    var rest = value - max;
    var n: usize = 1;
    while (rest >= 0x80) : (n += 1) {
        out[n] = 0x80 | @as(u8, @truncate(rest));
        rest >>= 7;
    }
    out[n] = @intCast(rest);
    return n + 1;
}

// ---------------------------------------------------------------------------------------------
// Dynamic table, RFC 7541 §2.3.2 and §4

pub const DynamicTable = struct {
    /// Entry octets, oldest first, in one run that is moved to the front when the next entry
    /// would pass the end. The buffer is twice the capacity, so a move happens at most once
    /// per `capacity` octets inserted.
    bytes: []u8,
    head: usize = 0,
    tail: usize = 0,
    /// Ring of entries; `first` is the oldest.
    ring: []Entry,
    first: usize = 0,
    count: usize = 0,
    /// RFC 7541 §4.1 size: octets plus 32 for each entry.
    size: usize = 0,
    /// The current maximum, at most `capacity`.
    max_size: usize,
    capacity: usize,

    const Entry = struct { off: u32, name_len: u32, value_len: u32 };

    pub fn init(gpa: Allocator, capacity: u32) Allocator.Error!DynamicTable {
        const bytes = try gpa.alloc(u8, @as(usize, capacity) * 2);
        errdefer gpa.free(bytes);
        const ring = try gpa.alloc(Entry, capacity / entry_overhead);
        return .{ .bytes = bytes, .ring = ring, .max_size = capacity, .capacity = capacity };
    }

    pub fn deinit(t: *DynamicTable, gpa: Allocator) void {
        gpa.free(t.bytes);
        gpa.free(t.ring);
        t.* = undefined;
    }

    /// Entry `i`, 0 being the newest (HPACK index 62). The slices live until the next insert.
    pub fn get(t: *const DynamicTable, i: usize) ?static_table.Entry {
        if (i >= t.count) return null;
        const e = t.ring[(t.first + (t.count - 1 - i)) % t.ring.len];
        const s = t.bytes[e.off..][0 .. e.name_len + e.value_len];
        return .{ .name = s[0..e.name_len], .value = s[e.name_len..] };
    }

    /// §4.3: a smaller maximum evicts.
    pub fn setMaxSize(t: *DynamicTable, max_size: u32) void {
        std.debug.assert(max_size <= t.capacity);
        t.max_size = max_size;
        t.evictTo(max_size);
    }

    fn evictTo(t: *DynamicTable, limit: usize) void {
        while (t.size > limit) {
            const e = t.ring[t.first];
            const len = e.name_len + e.value_len;
            t.head += len;
            t.size -= len + entry_overhead;
            t.first = (t.first + 1) % t.ring.len;
            t.count -= 1;
        }
        if (t.count == 0) {
            t.head = 0;
            t.tail = 0;
        }
    }

    /// §4.4: evict until the entry fits, then add it. One larger than the whole table empties
    /// it and is not added. `name` and `value` must not point into this table.
    pub fn insert(t: *DynamicTable, name: []const u8, value: []const u8) void {
        const len = name.len + value.len;
        if (len + entry_overhead > t.max_size) return t.evictTo(0);
        t.evictTo(t.max_size - len - entry_overhead);
        if (t.tail + len > t.bytes.len) {
            const live = t.bytes[t.head..t.tail];
            @memmove(t.bytes[0..live.len], live);
            for (0..t.count) |k| t.ring[(t.first + k) % t.ring.len].off -= @intCast(t.head);
            t.head = 0;
            t.tail = live.len;
        }
        @memcpy(t.bytes[t.tail..][0..name.len], name);
        @memcpy(t.bytes[t.tail + name.len ..][0..value.len], value);
        t.ring[(t.first + t.count) % t.ring.len] = .{
            .off = @intCast(t.tail),
            .name_len = @intCast(name.len),
            .value_len = @intCast(value.len),
        };
        t.tail += len;
        t.count += 1;
        t.size += len + entry_overhead;
    }
};

/// Static then dynamic, RFC 7541 §2.3.3. Null for index 0 and past the end.
fn lookup(table: *const DynamicTable, index: u32) ?static_table.Entry {
    if (index == 0) return null;
    if (index <= static_table.entries.len) return static_table.entries[index - 1];
    return table.get(index - static_table.entries.len - 1);
}

// ---------------------------------------------------------------------------------------------
// Decoder

/// Where a decoded header list goes: fixed storage, reused for every block.
pub const FieldList = struct {
    bytes: []u8,
    used: usize = 0,
    storage: []Field,
    count: usize = 0,
    /// Size as RFC 9113 §6.5.2 counts it, of the fields kept.
    size: usize = 0,
    max_size: usize,
    /// The block held more than `max_size`. The fields past it were decoded, so the dynamic
    /// table is right and the connection can go on, but they are not in the list.
    too_large: bool = false,
    /// Octets copied for the dynamic table alone since then.
    excess: usize = 0,

    /// `max_size` is the largest header list accepted (SETTINGS_MAX_HEADER_LIST_SIZE).
    pub fn init(gpa: Allocator, max_size: u32) Allocator.Error!FieldList {
        const bytes = try gpa.alloc(u8, max_size);
        errdefer gpa.free(bytes);
        const storage = try gpa.alloc(Field, max_size / entry_overhead);
        return .{ .bytes = bytes, .storage = storage, .max_size = max_size };
    }

    pub fn deinit(l: *FieldList, gpa: Allocator) void {
        gpa.free(l.bytes);
        gpa.free(l.storage);
        l.* = undefined;
    }

    pub fn clear(l: *FieldList) void {
        l.used = 0;
        l.count = 0;
        l.size = 0;
        l.too_large = false;
        l.excess = 0;
    }

    /// Valid until the list is cleared or decoded into again.
    pub fn fields(l: *const FieldList) []const Field {
        return l.storage[0..l.count];
    }
};

/// Every one of these is a connection error, of type COMPRESSION_ERROR (RFC 9113 §4.3) but for
/// the last.
pub const DecodeError = IntError || error{
    /// Index 0, or past the end of both tables.
    InvalidIndex,
    /// A string literal's Huffman data breaks RFC 7541 §5.2.
    InvalidHuffman,
    /// A size update above the limit we set, or after a field of the same block (§4.2).
    InvalidSizeUpdate,
    /// We lowered the limit and the peer acknowledged it, but the next block did not start
    /// with a size update (§4.2).
    MissingSizeUpdate,
    /// The block is over the list limit and goes on to insert large entries by two-octet
    /// references: ENHANCE_YOUR_CALM.
    TooManyInsertions,
};

pub const Decoder = struct {
    table: DynamicTable,
    /// The largest maximum the peer may select: our SETTINGS_HEADER_TABLE_SIZE.
    limit: u32,
    update_required: bool = false,
    /// Holds a literal on its way into the table when the field list is already full.
    scratch: []u8,

    /// `capacity`: the largest value `setLimit` will be given. The table starts at the
    /// protocol's 4096 or `capacity`, whichever is less.
    pub fn init(gpa: Allocator, capacity: u32) Allocator.Error!Decoder {
        var table = try DynamicTable.init(gpa, capacity);
        errdefer table.deinit(gpa);
        const start = @min(capacity, default_table_size);
        table.setMaxSize(start);
        return .{ .table = table, .limit = start, .scratch = try gpa.alloc(u8, capacity) };
    }

    pub fn deinit(d: *Decoder, gpa: Allocator) void {
        d.table.deinit(gpa);
        gpa.free(d.scratch);
        d.* = undefined;
    }

    /// Our SETTINGS_HEADER_TABLE_SIZE took effect: call it when the peer acknowledges.
    pub fn setLimit(d: *Decoder, limit: u32) void {
        std.debug.assert(limit <= d.table.capacity);
        d.limit = limit;
        d.update_required = d.table.max_size > limit;
    }

    /// Decode one complete header block into `list`, which is cleared first. After an error
    /// the table no longer matches the peer's and the connection must end.
    pub fn decode(d: *Decoder, block: []const u8, list: *FieldList) DecodeError!void {
        list.clear();
        var pos: usize = 0;
        var fields_seen = false;
        while (pos < block.len) {
            const b = block[pos];
            if (b & 0xe0 == 0x20) { // §6.3 size update
                if (fields_seen) return error.InvalidSizeUpdate;
                const size = try readInt(block, &pos, 5);
                if (size > d.limit) return error.InvalidSizeUpdate;
                d.table.setMaxSize(size);
                d.update_required = false;
                continue;
            }
            if (d.update_required) return error.MissingSizeUpdate;
            fields_seen = true;
            if (b & 0x80 != 0) { // §6.1 indexed
                const e = lookup(&d.table, try readInt(block, &pos, 7)) orelse return error.InvalidIndex;
                append(list, e.name, e.value);
            } else if (b & 0x40 != 0) { // §6.2.1 literal with incremental indexing
                try d.literal(block, &pos, 6, list, .auto, true);
            } else { // §6.2.2 without indexing, §6.2.3 never indexed
                try d.literal(block, &pos, 4, list, if (b & 0x10 != 0) .never else .auto, false);
            }
        }
    }

    fn append(list: *FieldList, name: []const u8, value: []const u8) void {
        const size = name.len + value.len + entry_overhead;
        if (list.too_large or size > list.max_size - list.size) {
            list.too_large = true;
            return;
        }
        const dst = list.bytes[list.used..][0 .. name.len + value.len];
        @memcpy(dst[0..name.len], name);
        @memcpy(dst[name.len..], value);
        push(list, dst, name.len, .auto);
    }

    fn push(list: *FieldList, octets: []u8, name_len: usize, indexing: Indexing) void {
        list.storage[list.count] = .{ .name = octets[0..name_len], .value = octets[name_len..], .indexing = indexing };
        list.count += 1;
        list.used += octets.len;
        list.size += octets.len + entry_overhead;
    }

    fn literal(
        d: *Decoder,
        block: []const u8,
        pos: *usize,
        prefix: u4,
        list: *FieldList,
        indexing: Indexing,
        index: bool,
    ) DecodeError!void {
        const name_index = try readInt(block, pos, prefix);
        const name: Str = if (name_index != 0)
            .{ .data = (lookup(&d.table, name_index) orelse return error.InvalidIndex).name, .huffman = false }
        else
            try readString(block, pos);
        const value = try readString(block, pos);

        // The field goes into the list first and from there into the table, so a name that
        // refers to an entry the insertion evicts (§4.4) has been copied by then.
        if (!list.too_large) {
            const room = @min(list.bytes.len - list.used, list.max_size - list.size -| entry_overhead);
            if (list.max_size - list.size >= entry_overhead) {
                if (try copyPair(name, value, list.bytes[list.used..][0..room])) |pair| {
                    push(list, pair.octets, pair.name_len, indexing);
                    if (index) d.table.insert(pair.octets[0..pair.name_len], pair.octets[pair.name_len..]);
                    return;
                }
            }
            list.too_large = true;
        }
        if (!index) return;
        // No room in the list, but the table must still follow the peer's. What does not fit
        // in `scratch` does not fit in the table either, and empties it.
        const pair_or_null = try copyPair(name, value, d.scratch);
        list.excess += if (pair_or_null) |pair| pair.octets.len else d.scratch.len;
        if (list.excess > 4 * (list.max_size + block.len)) return error.TooManyInsertions;
        if (pair_or_null) |pair| {
            d.table.insert(pair.octets[0..pair.name_len], pair.octets[pair.name_len..]);
        } else {
            d.table.evictTo(0);
        }
    }

    const Str = struct { data: []const u8, huffman: bool };

    /// §5.2
    fn readString(block: []const u8, pos: *usize) DecodeError!Str {
        if (pos.* >= block.len) return error.Truncated;
        const is_huffman = block[pos.*] & 0x80 != 0;
        const len = try readInt(block, pos, 7);
        if (len > block.len - pos.*) return error.Truncated;
        defer pos.* += len;
        return .{ .data = block[pos.*..][0..len], .huffman = is_huffman };
    }

    const Pair = struct { octets: []u8, name_len: usize };

    /// Name then value into `out`; null when they do not fit.
    fn copyPair(name: Str, value: Str, out: []u8) error{InvalidHuffman}!?Pair {
        const n = try copy(name, out) orelse return null;
        const v = try copy(value, out[n..]) orelse return null;
        return .{ .octets = out[0 .. n + v], .name_len = n };
    }

    fn copy(s: Str, out: []u8) error{InvalidHuffman}!?usize {
        if (s.huffman) {
            const got = huffman.decode(s.data, out) catch |e| switch (e) {
                error.NoSpaceLeft => return null,
                error.EosInData, error.PaddingTooLong, error.PaddingNotOnes => return error.InvalidHuffman,
            };
            return got.len;
        }
        if (s.data.len > out.len) return null;
        @memcpy(out[0..s.data.len], s.data);
        return s.data.len;
    }
};

// ---------------------------------------------------------------------------------------------
// Encoder

pub const Encoder = struct {
    table: DynamicTable,
    /// Use the Huffman code where it is not longer.
    use_huffman: bool = true,
    /// Size updates owed at the start of the next block (§4.2): the lowest maximum since the
    /// last block, then the current one.
    pending_min: ?u32 = null,

    /// `capacity` is the most memory to spend on the table, whatever the peer offers. The
    /// table starts at the protocol's 4096 or `capacity`, whichever is less.
    pub fn init(gpa: Allocator, capacity: u32) Allocator.Error!Encoder {
        var e: Encoder = .{ .table = try DynamicTable.init(gpa, capacity) };
        if (capacity < default_table_size) {
            // The peer's decoder starts at 4096; it must be told.
            e.pending_min = capacity;
        } else e.table.setMaxSize(default_table_size);
        return e;
    }

    pub fn deinit(e: *Encoder, gpa: Allocator) void {
        e.table.deinit(gpa);
        e.* = undefined;
    }

    /// The peer's SETTINGS_HEADER_TABLE_SIZE.
    pub fn setLimit(e: *Encoder, limit: u32) void {
        const new: u32 = @intCast(@min(limit, e.table.capacity));
        if (new == e.table.max_size) return;
        e.table.setMaxSize(new);
        e.pending_min = @min(new, e.pending_min orelse new);
    }

    /// An upper bound on what `encode` writes for `fields`.
    pub fn maxEncodedLen(fields: []const Field) usize {
        var n: usize = 2 * max_int_len;
        for (fields) |f| n += 3 * max_int_len + f.name.len + f.value.len;
        return n;
    }

    /// Encode one header block into `out`. NoSpaceLeft is decided before anything changes
    /// (`out` must hold `maxEncodedLen(fields)`), so a refused call can be retried.
    pub fn encode(e: *Encoder, fields: []const Field, out: []u8) error{NoSpaceLeft}![]u8 {
        if (out.len < maxEncodedLen(fields)) return error.NoSpaceLeft;
        var pos: usize = 0;
        if (e.pending_min) |min| {
            const now: u32 = @intCast(e.table.max_size);
            if (min < now) pos += writeInt(out[pos..], 0x20, 5, min);
            pos += writeInt(out[pos..], 0x20, 5, now);
            e.pending_min = null;
        }
        for (fields) |f| pos += e.field(f, out[pos..]);
        return out[0..pos];
    }

    fn field(e: *Encoder, f: Field, out: []u8) usize {
        const indexing = policy(f, e.table.max_size);
        const match = e.find(f, indexing == .never);
        if (match.exact) return writeInt(out, 0x80, 7, match.index);
        var pos = switch (indexing) {
            .auto => writeInt(out, 0x40, 6, match.index),
            .without => writeInt(out, 0x00, 4, match.index),
            .never => writeInt(out, 0x10, 4, match.index),
        };
        if (match.index == 0) pos += e.string(f.name, out[pos..]);
        pos += e.string(f.value, out[pos..]);
        if (indexing == .auto) e.table.insert(f.name, f.value);
        return pos;
    }

    /// Credentials stay out of the table, where an attacker who can add fields to the same
    /// connection could guess them by size (RFC 7541 §7.1). A short cookie is guessable, a
    /// long one is not. Values that rarely repeat would only push out ones that do.
    fn policy(f: Field, max_size: usize) Indexing {
        if (f.indexing != .auto) return f.indexing;
        const eql = std.mem.eql;
        if (eql(u8, f.name, "authorization") or eql(u8, f.name, "proxy-authorization")) return .never;
        if (eql(u8, f.name, "cookie") and f.value.len < 20) return .never;
        for ([_][]const u8{ ":path", "content-length", "etag", "if-none-match", "if-modified-since", "age" }) |n| {
            if (eql(u8, f.name, n)) return .without;
        }
        if (f.name.len + f.value.len + entry_overhead > max_size / 4 * 3) return .without;
        return .auto;
    }

    const Match = struct { index: u32 = 0, exact: bool = false };

    /// The best table reference: name and value, else name alone, else 0.
    fn find(e: *const Encoder, f: Field, name_only: bool) Match {
        var m: Match = .{};
        for (static_table.entries, 1..) |s, i| {
            if (consider(&m, s, f, @intCast(i), name_only)) return m;
        }
        for (0..e.table.count) |i| {
            const index: u32 = @intCast(static_table.entries.len + 1 + i);
            if (consider(&m, e.table.get(i).?, f, index, name_only)) return m;
        }
        return m;
    }

    fn consider(m: *Match, entry: static_table.Entry, f: Field, index: u32, name_only: bool) bool {
        if (!std.mem.eql(u8, entry.name, f.name)) return false;
        if (m.index == 0) m.index = index;
        if (name_only or !std.mem.eql(u8, entry.value, f.value)) return false;
        m.* = .{ .index = index, .exact = true };
        return true;
    }

    fn string(e: *const Encoder, s: []const u8, out: []u8) usize {
        if (e.use_huffman and s.len != 0) {
            const len = huffman.encodedLen(s);
            if (len <= s.len) {
                const n = writeInt(out, 0x80, 7, @intCast(len));
                // It cannot fail with `len` octets of room; if it did, the plain form below
                // is as valid.
                if (huffman.encode(s, out[n..][0..len])) |e_out| return n + e_out.len else |_| {}
            }
        }
        const n = writeInt(out, 0x00, 7, @intCast(s.len));
        @memcpy(out[n..][0..s.len], s);
        return n + s.len;
    }
};
