//! The index: records in zig_db's B+tree, so that everything one transaction changes commits,
//! rolls back and recovers together. FORMAT.md describes the records.
const std = @import("std");
const zdb = @import("zig_db");
const codec = @import("codec.zig");
const analyzer = @import("analyzer.zig");
const unicode = @import("unicode.zig");
const vectors = @import("vectors.zig");
const Posting = codec.Posting;
const Reader = codec.Reader;

pub const max_name = 32;
pub const max_fields = 16;
pub const max_field_name = 32;
pub const max_key = 255;
/// Bytes of one field of one document.
pub const max_text = 64 << 20;

/// The list of every document, stored like a term's.
pub const all_field: u8 = 0xFF;
pub const all_term = "*";

const format_version = 1;
/// A term whose postings and positions fit in this many bytes has no blocks of its own.
const inline_max = 160;
/// Position bytes of one block, unless a single document has more.
const max_position_bytes = 900;
/// A block left with fewer documents is joined with the next one.
const sparse = 32;

pub const Error = zdb.Error || error{
    InvalidName,
    InvalidConfig,
    /// The index exists with other fields or settings.
    ConfigMismatch,
    /// Written by a version of this library with another format.
    UnsupportedFormat,
    InvalidKey,
    WrongFieldCount,
    TextTooLarge,
    /// 2^32 - 2 documents have been added.
    IndexFull,
    /// A `Writer` has changed the index and `finish` was not called.
    Unfinished,
};

pub const Config = struct {
    fields: []const []const u8 = &.{"text"},
    analyzer: analyzer.Config = .{},
};

pub const Stats = struct {
    docs: u32 = 0,
    next_doc: u32 = 0,
    /// Terms in each field, over all documents.
    tokens: [max_fields]u64 = @splat(0),
};

// ---- keys -------------------------------------------------------------------------------

pub const Tag = enum(u8) {
    config = 'c',
    document = 'd',
    key = 'k',
    postings = 'p',
    positions = 'q',
    stats = 's',
    term = 't',
    vectors = 'v',
};

/// Room for any key this index makes.
pub const KeyBuf = [2 + max_name + 1 + @max(max_key, 1 + analyzer.max_term + 1 + 4)]u8;

fn readBe32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

/// How a term's postings are stored.
pub const TermRecord = struct {
    /// Documents that hold the term.
    df: u32,
    /// The only block and its positions, or null when there are block records.
    inline_: ?struct { block: []const u8, positions: []const u8 },
    /// With block records: how many, and the last document.
    blocks: u32 = 0,
    last: u32 = 0,

    pub fn parse(bytes: []const u8) codec.Error!TermRecord {
        var r: Reader = .{ .bytes = bytes };
        switch (try r.byte()) {
            0 => {
                const n = try r.varint(usize);
                const block = try r.slice(n);
                const b = try codec.Block.parse(block);
                return .{ .df = @intCast(b.count), .inline_ = .{ .block = block, .positions = r.rest() } };
            },
            1 => {
                const t: TermRecord = .{ .df = try r.varint(u32), .inline_ = null, .blocks = try r.varint(u32), .last = try r.varint(u32) };
                if (!r.done() or t.blocks == 0 or t.df < t.blocks or t.last == std.math.maxInt(u32)) return error.Corrupt;
                return t;
            },
            else => return error.Corrupt,
        }
    }
};

/// One posting while a term is rewritten. `positions` are varints: the first position, then
/// the distance of each from the one before.
const Item = struct { p: Posting, positions: []const u8 };

pub const Index = struct {
    name_buf: [max_name]u8 = undefined,
    name_len: u8,
    field_count: u8,
    field_bufs: [max_fields][max_field_name]u8 = undefined,
    field_lens: [max_fields]u8 = undefined,
    analyzer: analyzer.Config,
    /// Unicode version of the library that made the index. Words added by another one may be cut
    /// or folded differently.
    unicode_buf: [16]u8 = undefined,
    unicode_len: u8 = 0,

    pub fn name(ix: *const Index) []const u8 {
        return ix.name_buf[0..ix.name_len];
    }

    pub fn fieldName(ix: *const Index, i: usize) []const u8 {
        return ix.field_bufs[i][0..ix.field_lens[i]];
    }

    pub fn fieldNamed(ix: *const Index, n: []const u8) ?u8 {
        for (0..ix.field_count) |i| if (std.mem.eql(u8, ix.fieldName(i), n)) return @intCast(i);
        return null;
    }

    pub fn unicodeVersion(ix: *const Index) []const u8 {
        return ix.unicode_buf[0..ix.unicode_len];
    }

    // ---- keys ---------------------------------------------------------------------------

    pub fn recordKey(ix: *const Index, buf: *KeyBuf, tag: Tag, rest: []const u8) []const u8 {
        buf[0] = zdb.ns_search;
        buf[1] = ix.name_len;
        @memcpy(buf[2..][0..ix.name_len], ix.name());
        const at = 2 + @as(usize, ix.name_len);
        buf[at] = @intFromEnum(tag);
        @memcpy(buf[at + 1 ..][0..rest.len], rest);
        return buf[0 .. at + 1 + rest.len];
    }

    pub fn prefixLen(ix: *const Index) usize {
        return 3 + @as(usize, ix.name_len);
    }

    fn docKey(ix: *const Index, buf: *KeyBuf, doc: u32) []const u8 {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, doc, .big);
        return ix.recordKey(buf, .document, &b);
    }

    /// `term` is a field number and the term.
    pub fn termKey(ix: *const Index, buf: *KeyBuf, term: []const u8) []const u8 {
        return ix.recordKey(buf, .term, term);
    }

    /// Key of the block that ends at `last`; without it, what all of a term's blocks begin with.
    pub fn blockKey(ix: *const Index, buf: *KeyBuf, tag: Tag, term: []const u8, last: ?u32) []const u8 {
        const k = ix.recordKey(buf, tag, term);
        buf[k.len] = 0;
        const n = k.len + 1;
        const l = last orelse return buf[0..n];
        std.mem.writeInt(u32, buf[n..][0..4], l, .big);
        return buf[0 .. n + 4];
    }

    // ---- opening ------------------------------------------------------------------------

    /// Open the index `n`, making it if there is none.
    pub fn create(txn: *zdb.Txn, n: []const u8, config: Config) Error!Index {
        if (config.fields.len == 0 or config.fields.len > max_fields) return error.InvalidConfig;
        var ix: Index = .{ .name_len = try checkName(n), .field_count = @intCast(config.fields.len), .analyzer = config.analyzer };
        @memcpy(ix.name_buf[0..n.len], n);
        for (config.fields, 0..) |f, i| {
            if (!validFieldName(f)) return error.InvalidConfig;
            for (config.fields[0..i]) |o| if (std.mem.eql(u8, o, f)) return error.InvalidConfig;
            @memcpy(ix.field_bufs[i][0..f.len], f);
            ix.field_lens[i] = @intCast(f.len);
        }
        if (try open(txn, n)) |old| {
            if (old.field_count != ix.field_count or !std.meta.eql(old.analyzer, ix.analyzer)) return error.ConfigMismatch;
            for (0..ix.field_count) |i| if (!std.mem.eql(u8, old.fieldName(i), ix.fieldName(i))) return error.ConfigMismatch;
            return old;
        }
        try txn.checkWrite();
        ix.unicode_len = unicode.version.len;
        @memcpy(ix.unicode_buf[0..unicode.version.len], unicode.version);

        var v: [4 + 16 + max_fields * (1 + max_field_name)]u8 = undefined;
        v[0] = format_version;
        v[1] = @intFromBool(config.analyzer.strip_marks);
        v[2] = ix.unicode_len;
        @memcpy(v[3..][0..ix.unicode_len], ix.unicodeVersion());
        var at: usize = 3 + @as(usize, ix.unicode_len);
        v[at] = ix.field_count;
        at += 1;
        for (config.fields) |f| {
            v[at] = @intCast(f.len);
            @memcpy(v[at + 1 ..][0..f.len], f);
            at += 1 + f.len;
        }
        errdefer txn.failed = true;
        var kb: KeyBuf = undefined;
        try txn.putRaw(ix.recordKey(&kb, .config, ""), v[0..at]);
        try ix.putStats(txn, .{});
        return ix;
    }

    /// Null when the database holds no index `n`.
    pub fn open(txn: *zdb.Txn, n: []const u8) Error!?Index {
        var ix: Index = .{ .name_len = try checkName(n), .field_count = 0, .analyzer = .{} };
        @memcpy(ix.name_buf[0..n.len], n);
        var kb: KeyBuf = undefined;
        var r: Reader = .{ .bytes = (try txn.getRaw(ix.recordKey(&kb, .config, ""))) orelse return null };
        if (try r.byte() != format_version) return error.UnsupportedFormat;
        const flags = try r.byte();
        if (flags > 1) return error.UnsupportedFormat;
        ix.analyzer.strip_marks = flags & 1 != 0;
        ix.unicode_len = try r.byte();
        if (ix.unicode_len > ix.unicode_buf.len) return error.Corrupt;
        @memcpy(ix.unicode_buf[0..ix.unicode_len], try r.slice(ix.unicode_len));
        ix.field_count = try r.byte();
        if (ix.field_count == 0 or ix.field_count > max_fields) return error.Corrupt;
        for (0..ix.field_count) |i| {
            const len = try r.byte();
            if (len > max_field_name) return error.Corrupt;
            const f = try r.slice(len);
            if (!validFieldName(f)) return error.Corrupt;
            @memcpy(ix.field_bufs[i][0..len], f);
            ix.field_lens[i] = len;
        }
        if (!r.done()) return error.Corrupt;
        return ix;
    }

    fn checkName(n: []const u8) Error!u8 {
        if (n.len == 0 or n.len > max_name) return error.InvalidName;
        return @intCast(n.len);
    }

    /// What the query language can name: letters, digits, `_` and `-`, not first a digit or `-`.
    fn validFieldName(f: []const u8) bool {
        if (f.len == 0 or f.len > max_field_name) return false;
        for (f, 0..) |c, i| switch (c) {
            'a'...'z', 'A'...'Z', '_' => {},
            '0'...'9', '-' => if (i == 0) return false,
            else => return false,
        };
        return true;
    }

    // ---- reading ------------------------------------------------------------------------

    pub fn stats(ix: *const Index, txn: *zdb.Txn) Error!Stats {
        var kb: KeyBuf = undefined;
        var r: Reader = .{ .bytes = (try txn.getRaw(ix.recordKey(&kb, .stats, ""))) orelse return error.Unfinished };
        var s: Stats = .{ .docs = try r.varint(u32), .next_doc = try r.varint(u32) };
        for (s.tokens[0..ix.field_count]) |*t| t.* = try r.varint(u64);
        if (!r.done() or s.docs > s.next_doc or s.next_doc == std.math.maxInt(u32)) return error.Corrupt;
        return s;
    }

    fn putStats(ix: *const Index, txn: *zdb.Txn, s: Stats) Error!void {
        var v: [(2 + max_fields) * 10]u8 = undefined;
        var at = codec.putVarint(&v, s.docs);
        at += codec.putVarint(v[at..], s.next_doc);
        for (s.tokens[0..ix.field_count]) |t| at += codec.putVarint(v[at..], t);
        var kb: KeyBuf = undefined;
        try txn.putRaw(ix.recordKey(&kb, .stats, ""), v[0..at]);
    }

    pub fn termRecord(ix: *const Index, txn: *zdb.Txn, term: []const u8) Error!?TermRecord {
        var kb: KeyBuf = undefined;
        return try TermRecord.parse((try txn.getRaw(ix.termKey(&kb, term))) orelse return null);
    }

    /// The document stored under `key`.
    pub fn find(ix: *const Index, txn: *zdb.Txn, key: []const u8) Error!?u32 {
        if (key.len == 0 or key.len > max_key) return error.InvalidKey;
        var kb: KeyBuf = undefined;
        const v = (try txn.getRaw(ix.recordKey(&kb, .key, key))) orelse return null;
        if (v.len != 4) return error.Corrupt;
        return readBe32(v);
    }

    /// Whether document `doc` is there.
    pub fn has(ix: *const Index, txn: *zdb.Txn, doc: u32) Error!bool {
        var kb: KeyBuf = undefined;
        return (try txn.getRaw(ix.docKey(&kb, doc))) != null;
    }

    /// The key of a document found by a search. Valid until the next call on `txn`.
    pub fn keyOf(ix: *const Index, txn: *zdb.Txn, doc: u32) Error![]const u8 {
        var kb: KeyBuf = undefined;
        // A search only names documents that are there.
        var r: Reader = .{ .bytes = (try txn.getRaw(ix.docKey(&kb, doc))) orelse return error.Corrupt };
        return documentKey(&r);
    }

    fn documentKey(r: *Reader) codec.Error![]const u8 {
        const n = try r.byte();
        if (n == 0) return error.Corrupt;
        return r.slice(n);
    }
};

/// Walks the terms of a document record, field by field.
const Forward = struct {
    r: Reader,
    fields: u8,
    field: u8 = 0,
    left: u32 = 0,
    /// Words in the field, set when it begins.
    length: u32 = 0,
    lengths: [max_fields]u32 = @splat(0),
    /// The field number, then the term.
    buf: [1 + analyzer.max_term]u8 = undefined,
    len: usize = 0,

    fn init(record: []const u8, fields: u8) codec.Error!Forward {
        var f: Forward = .{ .r = .{ .bytes = record }, .fields = fields };
        _ = try Index.documentKey(&f.r);
        return f;
    }

    fn next(f: *Forward) codec.Error!?[]const u8 {
        while (f.left == 0) {
            if (f.field == f.fields) return if (f.r.done()) null else error.Corrupt;
            f.length = try f.r.varint(u32);
            f.left = try f.r.varint(u32);
            if (f.left > f.length or (f.left == 0) != (f.length == 0)) return error.Corrupt;
            f.lengths[f.field] = f.length;
            f.buf[0] = f.field;
            f.field += 1;
            f.len = 0;
        }
        f.left -= 1;
        const same = try f.r.byte();
        const more = try f.r.byte();
        if (same > f.len or more == 0 or @as(usize, same) + more > analyzer.max_term) return error.Corrupt;
        const tail = try f.r.slice(more);
        if (std.mem.indexOfScalar(u8, tail, 0) != null) return error.Corrupt;
        // Ascending, so that no term comes twice.
        if (same < f.len and tail[0] <= f.buf[1 + @as(usize, same)]) return error.Corrupt;
        @memcpy(f.buf[1 + @as(usize, same) ..][0..more], tail);
        f.len = @as(usize, same) + more;
        return f.buf[0 .. 1 + f.len];
    }
};

// ---- writing ----------------------------------------------------------------------------

/// Adds and deletes documents. Changes to the terms are gathered in memory and written in
/// order, when `Options.memory` is reached and in `finish`: call that before the transaction
/// commits, and before a search in the same transaction. An index committed without it is refused
/// with `error.Unfinished`. After an error the transaction can only be aborted.
pub const Writer = struct {
    ix: Index,
    txn: *zdb.Txn,
    gpa: std.mem.Allocator,
    options: Options,
    /// What the pending changes point into.
    arena: std.heap.ArenaAllocator,
    terms: std.StringHashMapUnmanaged(std.ArrayList(Change)) = .empty,
    held: usize = 0,
    stats: Stats,
    words: analyzer.Analyzer,
    vectors: ?vectors.Vectors,
    /// The stored statistics are gone until `finish` writes the new ones.
    open: bool = false,
    // Scratch space.
    spans: std.ArrayList(Span) = .empty,
    texts: std.ArrayList(u8) = .empty,
    record: std.ArrayList(u8) = .empty,

    pub const Options = struct {
        /// Bytes of pending changes to hold. The transaction holds what it has written as well.
        memory: usize = 64 << 20,
    };

    /// Without `add`, the document no longer has the term.
    const Change = struct { doc: u32, add: ?struct { tf: u32, len: u32, positions: []const u8 } };
    const Span = struct { at: usize, len: u32, position: u32 };

    /// Vectors are added to the index before this (`Vectors.create`).
    pub fn init(ix: Index, txn: *zdb.Txn, gpa: std.mem.Allocator, options: Options) vectors.Error!Writer {
        try txn.checkWrite();
        return .{
            .ix = ix,
            .txn = txn,
            .gpa = gpa,
            .options = options,
            .arena = .init(gpa),
            .stats = try ix.stats(txn),
            .words = .init(gpa, ix.analyzer),
            .vectors = try vectors.Vectors.open(&ix, txn),
        };
    }

    pub fn deinit(w: *Writer) void {
        w.arena.deinit();
        w.words.deinit();
        w.spans.deinit(w.gpa);
        w.texts.deinit(w.gpa);
        w.record.deinit(w.gpa);
    }

    /// Store a document under `key`, in place of the one that is there. `fields` holds the text
    /// of each field, in the order the index was made with. Returns the document's number, which
    /// it keeps when it is replaced. The vector of a replaced document goes with its text.
    pub fn put(w: *Writer, key: []const u8, fields: []const []const u8) vectors.Error!u32 {
        if (fields.len != w.ix.field_count) return error.WrongFieldCount;
        for (fields) |f| if (f.len > max_text) return error.TextTooLarge;
        try w.txn.checkWrite();
        const old = try w.ix.find(w.txn, key);
        errdefer w.txn.failed = true;
        try w.begin();
        const doc = old orelse w.stats.next_doc;
        if (old != null) {
            try w.unpost(doc);
            if (w.vectors) |*v| _ = try v.remove(w.txn, doc);
        } else {
            if (doc >= std.math.maxInt(u32) - 1) return error.IndexFull;
            w.stats.next_doc += 1;
            var kb: KeyBuf = undefined;
            var v: [4]u8 = undefined;
            std.mem.writeInt(u32, &v, doc, .big);
            try w.txn.putRaw(w.ix.recordKey(&kb, .key, key), &v);
            try w.change(&.{ all_field, all_term[0] }, .{ .doc = doc, .add = .{ .tf = 1, .len = 1, .positions = "" } });
        }
        w.stats.docs += 1;

        w.record.clearRetainingCapacity();
        try w.record.append(w.gpa, @intCast(key.len));
        try w.record.appendSlice(w.gpa, key);
        for (fields, 0..) |text, f| try w.post(doc, @intCast(f), text);
        var kb: KeyBuf = undefined;
        try w.txn.putRaw(w.ix.docKey(&kb, doc), w.record.items);
        if (w.held >= w.options.memory) try w.flush();
        return doc;
    }

    /// Give the document under `key` a vector, in place of the one it has; null takes it away.
    /// False if there is no such document.
    pub fn setVector(w: *Writer, key: []const u8, x: ?[]const f32) vectors.Error!bool {
        const v = if (w.vectors) |*v| v else return error.NoVectors;
        const doc = try w.ix.find(w.txn, key) orelse return false;
        if (x) |y| try v.set(w.txn, w.gpa, doc, y) else _ = try v.remove(w.txn, doc);
        return true;
    }

    /// False if there is no document under `key`.
    pub fn delete(w: *Writer, key: []const u8) vectors.Error!bool {
        try w.txn.checkWrite();
        const doc = try w.ix.find(w.txn, key) orelse return false;
        errdefer w.txn.failed = true;
        try w.begin();
        try w.unpost(doc);
        if (w.vectors) |*v| _ = try v.remove(w.txn, doc);
        try w.change(&.{ all_field, all_term[0] }, .{ .doc = doc, .add = null });
        var kb: KeyBuf = undefined;
        if (!try w.txn.deleteRaw(w.ix.recordKey(&kb, .key, key))) return error.Corrupt;
        if (!try w.txn.deleteRaw(w.ix.docKey(&kb, doc))) return error.Corrupt;
        if (w.held >= w.options.memory) try w.flush();
        return true;
    }

    /// Write everything that is pending. The writer can be used again.
    pub fn finish(w: *Writer) Error!void {
        try w.txn.checkWrite();
        errdefer w.txn.failed = true;
        try w.flush();
        try w.ix.putStats(w.txn, w.stats);
        w.open = false;
    }

    fn begin(w: *Writer) Error!void {
        if (w.open) return;
        var kb: KeyBuf = undefined;
        if (!try w.txn.deleteRaw(w.ix.recordKey(&kb, .stats, ""))) return error.Unfinished;
        w.open = true;
    }

    fn change(w: *Writer, term: []const u8, c: Change) Error!void {
        const a = w.arena.allocator();
        const e = try w.terms.getOrPut(a, term);
        if (!e.found_existing) {
            e.key_ptr.* = try a.dupe(u8, term);
            e.value_ptr.* = .empty;
            w.held += term.len + 64;
        }
        try e.value_ptr.append(a, c);
        w.held += @sizeOf(Change) + if (c.add) |x| x.positions.len else 0;
    }

    fn unpost(w: *Writer, doc: u32) Error!void {
        var kb: KeyBuf = undefined;
        const record = try w.gpa.dupe(u8, (try w.txn.getRaw(w.ix.docKey(&kb, doc))) orelse return error.Corrupt);
        defer w.gpa.free(record);
        var f = try Forward.init(record, w.ix.field_count);
        while (try f.next()) |term| try w.change(term, .{ .doc = doc, .add = null });
        for (w.stats.tokens[0..w.ix.field_count], f.lengths[0..w.ix.field_count]) |*t, len|
            t.* = std.math.sub(u64, t.*, len) catch return error.Corrupt;
        w.stats.docs = std.math.sub(u32, w.stats.docs, 1) catch return error.Corrupt;
    }

    fn post(w: *Writer, doc: u32, field: u8, text: []const u8) Error!void {
        w.spans.clearRetainingCapacity();
        w.texts.clearRetainingCapacity();
        w.words.start(text);
        while (try w.words.next()) |t| {
            try w.spans.append(w.gpa, .{ .at = w.texts.items.len, .len = @intCast(t.term.len), .position = t.position });
            try w.texts.appendSlice(w.gpa, t.term);
        }
        const all = w.spans.items;
        const texts = w.texts.items;
        const length: u32 = @intCast(all.len);
        w.stats.tokens[field] = std.math.add(u64, w.stats.tokens[field], length) catch return error.Corrupt;
        std.sort.pdq(Span, all, texts, struct {
            fn less(t: []const u8, a: Span, b: Span) bool {
                return switch (std.mem.order(u8, t[a.at..][0..a.len], t[b.at..][0..b.len])) {
                    .lt => true,
                    .gt => false,
                    .eq => a.position < b.position,
                };
            }
        }.less);
        var distinct: u32 = 0;
        for (all, 0..) |s, i| {
            if (i == 0 or !std.mem.eql(u8, spanText(texts, all[i - 1]), spanText(texts, s))) distinct += 1;
        }
        try codec.appendVarint(w.gpa, &w.record, length);
        try codec.appendVarint(w.gpa, &w.record, distinct);

        var key: [1 + analyzer.max_term]u8 = undefined;
        key[0] = field;
        var before: []const u8 = "";
        var i: usize = 0;
        while (i < all.len) {
            const term = spanText(texts, all[i]);
            var positions: std.ArrayList(u8) = .empty;
            const a = w.arena.allocator();
            var last: u32 = 0;
            const first = i;
            while (i < all.len and std.mem.eql(u8, spanText(texts, all[i]), term)) : (i += 1) {
                try codec.appendVarint(a, &positions, all[i].position - last);
                last = all[i].position;
            }
            @memcpy(key[1..][0..term.len], term);
            try w.change(key[0 .. 1 + term.len], .{ .doc = doc, .add = .{ .tf = @intCast(i - first), .len = length, .positions = positions.items } });
            const same = std.mem.indexOfDiff(u8, before, term) orelse term.len;
            try w.record.append(w.gpa, @intCast(same));
            try w.record.append(w.gpa, @intCast(term.len - same));
            try w.record.appendSlice(w.gpa, term[same..]);
            before = term;
        }
    }

    fn spanText(texts: []const u8, s: Span) []const u8 {
        return texts[s.at..][0..s.len];
    }

    fn flush(w: *Writer) Error!void {
        const Entry = struct { term: []const u8, changes: []Change };
        var list: std.ArrayList(Entry) = .empty;
        defer list.deinit(w.gpa);
        try list.ensureTotalCapacity(w.gpa, w.terms.count());
        var it = w.terms.iterator();
        // zig-lens-ignore: ASSUME-CAPACITY one entry per term, as many as were reserved
        while (it.next()) |e| list.appendAssumeCapacity(.{ .term = e.key_ptr.*, .changes = e.value_ptr.items });
        std.sort.pdq(Entry, list.items, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                return std.mem.order(u8, a.term, b.term) == .lt;
            }
        }.less);
        var scratch: std.heap.ArenaAllocator = .init(w.gpa);
        defer scratch.deinit();
        for (list.items) |e| {
            _ = scratch.reset(.{ .retain_with_limit = 1 << 20 });
            var m: Merge = .{ .ix = &w.ix, .txn = w.txn, .a = scratch.allocator(), .term = e.term };
            try m.apply(latest(e.changes));
        }
        w.terms = .empty;
        _ = w.arena.reset(.{ .retain_with_limit = 1 << 20 });
        w.held = 0;
    }

    /// In order of document, and only the last change to each.
    fn latest(changes: []Change) []Change {
        std.sort.block(Change, changes, {}, struct {
            fn less(_: void, a: Change, b: Change) bool {
                return a.doc < b.doc;
            }
        }.less);
        var n: usize = 0;
        for (changes) |c| {
            if (n > 0 and changes[n - 1].doc == c.doc) n -= 1;
            changes[n] = c;
            n += 1;
        }
        return changes[0..n];
    }
};

/// Applies sorted changes to one term's postings, reading and writing only the blocks they
/// fall in.
const Merge = struct {
    ix: *const Index,
    txn: *zdb.Txn,
    a: std.mem.Allocator,
    term: []const u8,
    df: u32 = 0,
    blocks: u32 = 0,
    items: std.ArrayList(Item) = .empty,

    fn apply(m: *Merge, changes: []const Writer.Change) Error!void {
        const old = try m.ix.termRecord(m.txn, m.term);
        const rec = old orelse {
            try m.merge(&.{}, changes);
            return m.finish(null);
        };
        if (rec.inline_) |x| {
            const block = try m.a.dupe(u8, x.block);
            const positions = try m.a.dupe(u8, x.positions);
            var before: std.ArrayList(Item) = .empty;
            try m.read(&before, block, positions);
            try m.merge(before.items, changes);
            return m.finish(null);
        }
        m.df = rec.df;
        m.blocks = rec.blocks;
        var last = rec.last;
        var left = changes;
        // Where the block taken before this one ended: `codec.encode` needs documents to ascend.
        var after: ?u32 = null;
        while (left.len > 0) {
            // The block the next change falls in: past the end, the last one.
            var before: std.ArrayList(Item) = .empty;
            var end = try m.take(&before, @min(left[0].doc, last), after);
            if (end > last) return error.Corrupt;
            after = end;
            var here = m.upTo(left, end, last);
            m.items = .empty;
            try m.merge(before.items, left[0..here]);
            left = left[here..];
            // Join what has become too small with its neighbour.
            while (m.items.items.len < sparse and end != last) {
                before = .empty;
                end = try m.take(&before, end + 1, after);
                if (end > last) return error.Corrupt;
                after = end;
                here = m.upTo(left, end, last);
                try m.merge(before.items, left[0..here]);
                left = left[here..];
            }
            const items = m.items.items;
            const at_end = end == last;
            if (at_end) {
                if (m.blocks == 0) return m.finish(null);
                last = if (items.len > 0) items[items.len - 1].p.doc else try m.lastBlock();
            }
            try m.write(items, at_end);
        }
        if (m.blocks == 1) {
            // One block may fit in the term's record again.
            var only: std.ArrayList(Item) = .empty;
            var kb: KeyBuf = undefined;
            const v = (try m.txn.getRaw(m.ix.blockKey(&kb, .postings, m.term, last))) orelse return error.Corrupt;
            if (v.len < inline_max) {
                // Alone, and perhaps written a moment ago: nothing to come after.
                _ = try m.take(&only, last, null);
                m.items = only;
                return m.finish(null);
            }
        }
        try m.finish(last);
    }

    /// How many of the changes belong to the block that ends at `end`.
    fn upTo(m: *Merge, changes: []const Writer.Change, end: u32, last: u32) usize {
        _ = m;
        if (end == last) return changes.len;
        var n: usize = 0;
        while (n < changes.len and changes[n].doc <= end) n += 1;
        return n;
    }

    /// Append `before` with `changes` applied to `items`.
    fn merge(m: *Merge, before: []const Item, changes: []const Writer.Change) Error!void {
        var i: usize = 0;
        for (changes) |c| {
            while (i < before.len and before[i].p.doc < c.doc) : (i += 1) try m.items.append(m.a, before[i]);
            if (i < before.len and before[i].p.doc == c.doc) i += 1;
            const x = c.add orelse continue;
            try m.items.append(m.a, .{ .p = .{ .doc = c.doc, .tf = x.tf, .len = x.len }, .positions = x.positions });
        }
        try m.items.appendSlice(m.a, before[i..]);
    }

    fn read(m: *Merge, out: *std.ArrayList(Item), block: []const u8, positions: []const u8) Error!void {
        const b = try codec.Block.parse(block);
        var docs: [codec.max_block]u32 = undefined;
        var tfs: [codec.max_block]u32 = undefined;
        var lens: [codec.max_block]u32 = undefined;
        try b.docs(&docs);
        try b.weights(&tfs, &lens);
        var r: Reader = .{ .bytes = positions };
        for (docs[0..b.count], tfs[0..b.count], lens[0..b.count]) |doc, tf, len| {
            const from = r.at;
            if (m.term[0] != all_field) try skipPositions(&r, tf);
            try out.append(m.a, .{ .p = .{ .doc = doc, .tf = tf, .len = len }, .positions = positions[from..r.at] });
        }
        if (!r.done()) return error.Corrupt;
    }

    /// Read and delete the block with the first `last` at or after `doc`; returns that `last`.
    /// The block must begin behind `after`.
    fn take(m: *Merge, out: *std.ArrayList(Item), doc: u32, after: ?u32) Error!u32 {
        var kb: KeyBuf = undefined;
        const prefix = m.ix.blockKey(&kb, .postings, m.term, null).len;
        const last, const block = blk: {
            var cur = m.txn.cursorRaw();
            defer cur.deinit();
            const e = (try cur.seek(m.ix.blockKey(&kb, .postings, m.term, doc))) orelse return error.Corrupt;
            if (e.key.len != prefix + 4 or !std.mem.eql(u8, e.key[0..prefix], kb[0..prefix])) return error.Corrupt;
            break :blk .{ readBe32(e.key[prefix..]), try m.a.dupe(u8, e.value) };
        };
        const b = try codec.Block.parse(block);
        if (last < doc or b.last != last) return error.Corrupt;
        if (after) |x| if (b.first <= x) return error.Corrupt;
        var positions: []const u8 = "";
        if (m.term[0] != all_field) {
            const k = m.ix.blockKey(&kb, .positions, m.term, last);
            positions = try m.a.dupe(u8, (try m.txn.getRaw(k)) orelse return error.Corrupt);
            _ = try m.txn.deleteRaw(k);
        }
        _ = try m.txn.deleteRaw(m.ix.blockKey(&kb, .postings, m.term, last));
        const n = out.items.len;
        try m.read(out, block, positions);
        m.df = std.math.sub(u32, m.df, @intCast(out.items.len - n)) catch return error.Corrupt;
        m.blocks = std.math.sub(u32, m.blocks, 1) catch return error.Corrupt;
        return last;
    }

    fn lastBlock(m: *Merge) Error!u32 {
        var kb: KeyBuf = undefined;
        const prefix = m.ix.blockKey(&kb, .postings, m.term, null).len;
        var cur = m.txn.cursorRaw();
        defer cur.deinit();
        // The term's own record sorts behind its blocks, so there is something to step back from.
        _ = (try cur.seek(m.ix.blockKey(&kb, .postings, m.term, std.math.maxInt(u32)))) orelse return error.Corrupt;
        const e = (try cur.prev()) orelse return error.Corrupt;
        if (e.key.len != prefix + 4 or !std.mem.eql(u8, e.key[0..prefix], kb[0..prefix])) return error.Corrupt;
        return readBe32(e.key[prefix..]);
    }

    /// Blocks for `items`. At the end of the list they are filled, elsewhere evened out, which
    /// leaves room for the next change.
    fn write(m: *Merge, items: []const Item, at_end: bool) Error!void {
        const parts = @max(1, (items.len + codec.max_block - 1) / codec.max_block);
        const most = if (at_end) codec.max_block else (items.len + parts - 1) / parts;
        var i: usize = 0;
        while (i < items.len) {
            var n: usize = 1;
            var bytes = items[i].positions.len;
            while (i + n < items.len and n < most and bytes + items[i + n].positions.len <= max_position_bytes) : (n += 1)
                bytes += items[i + n].positions.len;
            const part = items[i..][0..n];
            i += n;
            const last = part[n - 1].p.doc;
            var bb: [codec.max_bytes]u8 = undefined;
            const block = encodeItems(part, &bb);
            var kb: KeyBuf = undefined;
            try m.txn.putRaw(m.ix.blockKey(&kb, .postings, m.term, last), block);
            if (m.term[0] != all_field) {
                const positions = try joined(m.a, part);
                try m.txn.putRaw(m.ix.blockKey(&kb, .positions, m.term, last), positions);
            }
            m.df = std.math.add(u32, m.df, @intCast(n)) catch return error.Corrupt;
            m.blocks = std.math.add(u32, m.blocks, 1) catch return error.Corrupt;
        }
    }

    /// Write the term's record: with `last`, of a term that has blocks, otherwise for `items`,
    /// which is all there is.
    fn finish(m: *Merge, last: ?u32) Error!void {
        var kb: KeyBuf = undefined;
        const items = m.items.items;
        var end = last;
        if (last == null) {
            if (items.len == 0) {
                _ = try m.txn.deleteRaw(m.ix.termKey(&kb, m.term));
                return;
            }
            if (items.len <= codec.max_block) {
                var bb: [codec.max_bytes]u8 = undefined;
                const block = encodeItems(items, &bb);
                const positions = try joined(m.a, items);
                if (block.len + positions.len <= inline_max) {
                    var v: [1 + 10 + inline_max]u8 = undefined;
                    v[0] = 0;
                    const n = 1 + codec.putVarint(v[1..], block.len);
                    @memcpy(v[n..][0..block.len], block);
                    @memcpy(v[n + block.len ..][0..positions.len], positions);
                    return m.txn.putRaw(m.ix.termKey(&kb, m.term), v[0 .. n + block.len + positions.len]);
                }
            }
            try m.write(items, true);
            end = items[items.len - 1].p.doc;
        }
        var v: [1 + 3 * 10]u8 = undefined;
        v[0] = 1;
        var n = 1 + codec.putVarint(v[1..], m.df);
        n += codec.putVarint(v[n..], m.blocks);
        n += codec.putVarint(v[n..], end.?);
        try m.txn.putRaw(m.ix.termKey(&kb, m.term), v[0..n]);
    }

    fn encodeItems(items: []const Item, out: *[codec.max_bytes]u8) []const u8 {
        var ps: [codec.max_block]Posting = undefined;
        for (items, ps[0..items.len]) |x, *p| p.* = x.p;
        return codec.encode(ps[0..items.len], out);
    }

    fn joined(a: std.mem.Allocator, items: []const Item) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (items) |x| try out.appendSlice(a, x.positions);
        return out.items;
    }
};

pub fn skipPositions(r: *Reader, count: u32) codec.Error!void {
    var left = count;
    while (left > 0) : (left -= 1) {
        while (try r.byte() >= 0x80) {}
    }
}

// ---- checking ---------------------------------------------------------------------------

pub const Report = struct { docs: u64 = 0, terms: u64 = 0, blocks: u64 = 0, postings: u64 = 0, positions: u64 = 0, vectors: u64 = 0 };

/// Read the whole index and compare every record with the others: each document's terms are
/// posted, nothing else is, counts and lengths add up, positions are in order, impacts bound
/// their block. `error.Corrupt` if any of it is wrong. Memory: 24 bytes for each document.
pub fn check(ix: *const Index, txn: *zdb.Txn, gpa: std.mem.Allocator) vectors.Error!Report {
    const s = try ix.stats(txn);
    var rep: Report = .{};
    // A sum over (term, document) pairs, from both sides. Not a defence against forgery.
    const Seen = struct { hash: u64 = 0, there: bool = false };
    const Count = struct { doc: u32, seen: Seen };
    var docs: std.ArrayList(Count) = .empty;
    defer docs.deinit(gpa);
    var tokens: [max_fields]u64 = @splat(0);

    // The B+tree checks that keys ascend, so walking each kind of record in order is enough.
    var kb: KeyBuf = undefined;
    const at = ix.prefixLen();
    {
        var cur = txn.cursorRaw();
        defer cur.deinit();
        var e = try cur.seek(ix.recordKey(&kb, .document, ""));
        while (e) |kv| : (e = try cur.next()) {
            if (!std.mem.startsWith(u8, kv.key, kb[0..at])) break;
            if (kv.key.len != at + 4) return error.Corrupt;
            const doc = readBe32(kv.key[at..]);
            if (doc >= s.next_doc) return error.Corrupt;
            var r: Reader = .{ .bytes = kv.value };
            var kb2: KeyBuf = undefined;
            const v = (try txn.getRaw(ix.recordKey(&kb2, .key, try Index.documentKey(&r)))) orelse return error.Corrupt;
            if (v.len != 4 or readBe32(v) != doc) return error.Corrupt;
            var f = try Forward.init(kv.value, ix.field_count);
            var seen: Seen = .{ .there = true };
            while (try f.next()) |term| seen.hash +%= pairHash(term, f.length);
            for (tokens[0..ix.field_count], f.lengths[0..ix.field_count]) |*t, len| t.* +|= len;
            try docs.append(gpa, .{ .doc = doc, .seen = seen });
        }
    }
    rep.docs = docs.items.len;
    if (rep.docs != s.docs or !std.mem.eql(u64, &tokens, &s.tokens)) return error.Corrupt;
    if (try countRecords(ix, txn, .key) != rep.docs) return error.Corrupt;

    var cur = txn.cursorRaw();
    defer cur.deinit();
    var e = try cur.seek(ix.termKey(&kb, ""));
    while (e) |kv| : (e = try cur.next()) {
        if (!std.mem.startsWith(u8, kv.key, kb[0..at])) break;
        const term = kv.key[at..];
        const is_all = std.mem.eql(u8, term, &.{ all_field, all_term[0] });
        if (term.len < 2 or term.len > 1 + analyzer.max_term) return error.Corrupt;
        if (!is_all and term[0] >= ix.field_count) return error.Corrupt;
        rep.terms += 1;
        var it: BlockWalk = .{ .ix = ix, .txn = txn, .term = term, .rec = try TermRecord.parse(kv.value), .cur = txn.cursorRaw() };
        defer it.cur.deinit();
        var df: u64 = 0;
        var blocks: u32 = 0;
        var next_doc: u64 = 0;
        while (try it.next()) |x| {
            const b = try codec.Block.parse(x.block);
            blocks += 1;
            var ds: [codec.max_block]u32 = undefined;
            var tfs: [codec.max_block]u32 = undefined;
            var lens: [codec.max_block]u32 = undefined;
            try b.docs(&ds);
            try b.weights(&tfs, &lens);
            if (b.first < next_doc) return error.Corrupt;
            next_doc = @as(u64, b.last) + 1;
            df += b.count;
            var r: Reader = .{ .bytes = x.positions };
            for (ds[0..b.count], tfs[0..b.count], lens[0..b.count]) |doc, tf, len| {
                for (b.impacts[0..b.impact_count]) |i| {
                    if (i.tf >= tf and i.len <= len) break;
                } else return error.Corrupt;
                const c = std.sort.binarySearch(Count, docs.items, doc, struct {
                    fn order(k: u32, y: Count) std.math.Order {
                        return std.math.order(k, y.doc);
                    }
                }.order) orelse return error.Corrupt;
                if (is_all) {
                    if (tf != 1 or len != 1) return error.Corrupt;
                    continue;
                }
                docs.items[c].seen.hash -%= pairHash(term, len);
                var p: u64 = 0;
                for (0..tf) |n| {
                    const d = try r.varint(u32);
                    if (n > 0 and d == 0) return error.Corrupt;
                    p += d;
                    if (p >= len) return error.Corrupt;
                }
                rep.positions += tf;
            }
            if (!r.done()) return error.Corrupt;
        }
        rep.blocks += blocks;
        rep.postings += df;
        const rec = it.rec;
        if (df != rec.df or (rec.inline_ == null and (blocks != rec.blocks or next_doc != @as(u64, rec.last) + 1))) return error.Corrupt;
        if (is_all and df != s.docs) return error.Corrupt;
    }
    for (docs.items) |d| if (d.seen.hash != 0) return error.Corrupt;
    if (s.docs > 0 and (try ix.termRecord(txn, &.{ all_field, all_term[0] })) == null) return error.Corrupt;
    // No block without a term, no positions without a block.
    var stored: u64 = 0;
    var all: u64 = 0;
    var inlined: u64 = 0;
    {
        var c = txn.cursorRaw();
        defer c.deinit();
        var x = try c.seek(ix.termKey(&kb, ""));
        while (x) |kv| : (x = try c.next()) {
            if (!std.mem.startsWith(u8, kv.key, kb[0..at])) break;
            const rec = try TermRecord.parse(kv.value);
            stored += rec.blocks;
            if (kv.key[at] == all_field) all += rec.blocks;
            inlined += @intFromBool(rec.inline_ != null);
        }
    }
    if (rep.blocks != stored + inlined) return error.Corrupt;
    if (try countRecords(ix, txn, .postings) != stored) return error.Corrupt;
    if (try countRecords(ix, txn, .positions) != stored - all) return error.Corrupt;
    if (try vectors.Vectors.open(ix, txn)) |v| rep.vectors = try v.check(ix, txn);
    return rep;
}

fn pairHash(term: []const u8, len: u32) u64 {
    return std.hash.Wyhash.hash(len, term);
}

fn countRecords(ix: *const Index, txn: *zdb.Txn, tag: Tag) Error!u64 {
    var kb: KeyBuf = undefined;
    const prefix = ix.recordKey(&kb, tag, "");
    var cur = txn.cursorRaw();
    defer cur.deinit();
    var n: u64 = 0;
    var e = try cur.seek(prefix);
    while (e) |kv| : (e = try cur.next()) {
        if (!std.mem.startsWith(u8, kv.key, prefix)) break;
        n += 1;
    }
    return n;
}

const BlockWalk = struct {
    ix: *const Index,
    txn: *zdb.Txn,
    term: []const u8,
    rec: TermRecord,
    cur: zdb.Cursor,
    state: enum { start, walking, done } = .start,

    const Pair = struct { block: []const u8, positions: []const u8 };

    fn next(w: *BlockWalk) Error!?Pair {
        var kb: KeyBuf = undefined;
        const prefix = w.ix.blockKey(&kb, .postings, w.term, null);
        const e = switch (w.state) {
            .done => return null,
            .start => blk: {
                if (w.rec.inline_) |x| {
                    w.state = .done;
                    return .{ .block = x.block, .positions = x.positions };
                }
                w.state = .walking;
                break :blk try w.cur.seek(prefix);
            },
            .walking => try w.cur.next(),
        };
        const kv = e orelse return null;
        if (kv.key.len != prefix.len + 4 or !std.mem.startsWith(u8, kv.key, prefix)) return null;
        const last = readBe32(kv.key[prefix.len..]);
        if ((try codec.Block.parse(kv.value)).last != last) return error.Corrupt;
        if (w.term[0] == all_field) return .{ .block = kv.value, .positions = "" };
        const positions = (try w.txn.getRaw(w.ix.blockKey(&kb, .positions, w.term, last))) orelse return error.Corrupt;
        return .{ .block = kv.value, .positions = positions };
    }
};
