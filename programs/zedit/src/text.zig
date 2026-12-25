//! The text buffer: a piece tree.
//!
//! Bytes live in chunks (parts of the loaded file, or typed and pasted text) that never
//! change or move once written. The text is a sequence of pieces, each a range of one chunk,
//! kept in a treap whose nodes sum the bytes and newlines below them. Insert, delete, "which
//! line is this offset on" and "where does line N start" take time logarithmic in the number
//! of pieces plus a scan of one piece, and a piece is at most `max_piece` bytes.
//!
//! The bytes are never interpreted here except to count `\n`, so what goes in comes out.
//!
//! Changes allocate first and then cannot fail, so an out-of-memory error leaves the text as
//! it was. Tree priorities come from a generator seeded by the caller; the tree's depth does
//! not depend on the text.

const std = @import("std");
const utf8 = @import("utf8.zig");
const unicode = @import("unicode.zig");

const Allocator = std.mem.Allocator;

pub const max_piece = 64 * 1024;
const add_chunk_size = 64 * 1024;
const max_chunk = 1 << 30;
/// Longest grapheme cluster, in code points. Longer runs (only ever hostile ones) are cut, so
/// that no key press costs more than this.
pub const max_cluster = 1024;

pub const Error = error{ OutOfMemory, TooLarge };

pub const Piece = struct {
    chunk: u32,
    start: u32,
    len: u32,
    newlines: u32,
};

const Chunk = struct {
    /// The whole allocation; `used` bytes of it are text.
    mem: []u8,
    used: u32,
};

const nil: u32 = 0;

const Node = struct {
    piece: Piece = .{ .chunk = 0, .start = 0, .len = 0, .newlines = 0 },
    pri: u32 = 0,
    left: u32 = nil,
    right: u32 = nil,
    bytes: u64 = 0,
    newlines: u64 = 0,
};

pub fn countNewlines(s: []const u8) u32 {
    const V = @Vector(32, u8);
    var n: u32 = 0;
    var i: usize = 0;
    while (i + 32 <= s.len) : (i += 32) {
        const v: V = s[i..][0..32].*;
        const m: u32 = @bitCast(v == @as(V, @splat('\n')));
        n += @popCount(m);
    }
    for (s[i..]) |b| n += @intFromBool(b == '\n');
    return n;
}

pub const Text = struct {
    gpa: Allocator,
    chunks: std.ArrayListUnmanaged(Chunk) = .empty,
    /// Node 0 is the empty tree.
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    /// Freed nodes, linked through `left`.
    free: u32 = nil,
    free_count: u32 = 0,
    root: u32 = nil,
    /// The chunk small insertions are written into.
    add: ?u32 = null,
    rng: u64,

    pub fn init(gpa: Allocator, seed: u64) Error!Text {
        var t: Text = .{ .gpa = gpa, .rng = seed | 1 };
        try t.nodes.append(gpa, .{});
        return t;
    }

    pub fn deinit(t: *Text) void {
        for (t.chunks.items) |c| t.gpa.free(c.mem);
        t.chunks.deinit(t.gpa);
        t.nodes.deinit(t.gpa);
        t.* = undefined;
    }

    pub fn len(t: *const Text) u64 {
        return t.nodes.items[t.root].bytes;
    }

    pub fn newlines(t: *const Text) u64 {
        return t.nodes.items[t.root].newlines;
    }

    /// Lines as an editor counts them: one more than the newlines.
    pub fn lineCount(t: *const Text) u64 {
        return t.newlines() + 1;
    }

    pub fn pieceBytes(t: *const Text, p: Piece) []const u8 {
        return t.chunks.items[p.chunk].mem[p.start..][0..p.len];
    }

    // ---- storage ----

    /// Take ownership of `bytes` (allocated with this text's allocator) as a chunk. On error
    /// the caller still owns it.
    pub fn adoptChunk(t: *Text, bytes: []u8) Error!u32 {
        if (bytes.len > max_chunk or t.chunks.items.len >= std.math.maxInt(u32)) return error.TooLarge;
        try t.chunks.append(t.gpa, .{ .mem = bytes, .used = @intCast(bytes.len) });
        return @intCast(t.chunks.items.len - 1);
    }

    /// Copy `bytes` into chunks and append the pieces that describe them to `out`.
    pub fn store(t: *Text, bytes: []const u8, out: *std.ArrayListUnmanaged(Piece)) Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            if (rest.len >= add_chunk_size / 4) {
                const n = @min(rest.len, 1 << 20);
                const mem = try t.gpa.dupe(u8, rest[0..n]);
                errdefer t.gpa.free(mem);
                try out.ensureUnusedCapacity(t.gpa, n / max_piece + 1);
                const c = try t.adoptChunk(mem);
                appendPieces(t, c, out);
                rest = rest[n..];
                continue;
            }
            const c = blk: {
                if (t.add) |c| {
                    if (t.chunks.items[c].used < add_chunk_size) break :blk c;
                }
                const mem = try t.gpa.alloc(u8, add_chunk_size);
                errdefer t.gpa.free(mem);
                const c = try t.adoptChunk(mem);
                t.chunks.items[c].used = 0;
                t.add = c;
                break :blk c;
            };
            try out.ensureUnusedCapacity(t.gpa, 1);
            const ch = &t.chunks.items[c];
            const n: u32 = @intCast(@min(rest.len, add_chunk_size - ch.used));
            @memcpy(ch.mem[ch.used..][0..n], rest[0..n]);
            // zig-lens-ignore: ASSUME-CAPACITY one slot reserved four lines up
            out.appendAssumeCapacity(.{ .chunk = c, .start = ch.used, .len = n, .newlines = countNewlines(rest[0..n]) });
            ch.used += n;
            rest = rest[n..];
        }
    }

    /// Describe all of chunk `c` as pieces; `out` has room.
    fn appendPieces(t: *const Text, c: u32, out: *std.ArrayListUnmanaged(Piece)) void {
        const bytes = t.chunks.items[c].mem;
        var at: usize = 0;
        while (at < bytes.len) {
            const n = @min(bytes.len - at, max_piece);
            // zig-lens-ignore: ASSUME-CAPACITY both callers reserve len / max_piece + 1
            out.appendAssumeCapacity(.{
                .chunk = c,
                .start = @intCast(at),
                .len = @intCast(n),
                .newlines = countNewlines(bytes[at..][0..n]),
            });
            at += n;
        }
    }

    /// Put a loaded chunk after everything else, taking ownership of `bytes`. On error the
    /// caller still owns it and the text is unchanged.
    pub fn appendOwned(t: *Text, bytes: []u8) Error!void {
        if (bytes.len == 0) {
            t.gpa.free(bytes);
            return;
        }
        var list: std.ArrayListUnmanaged(Piece) = .empty;
        defer list.deinit(t.gpa);
        try list.ensureUnusedCapacity(t.gpa, bytes.len / max_piece + 1);
        try t.reserve(bytes.len / max_piece + 2);
        const c = try t.adoptChunk(bytes);
        t.appendPieces(c, &list);
        for (list.items) |p| t.root = t.merge(t.root, t.take(p));
    }

    // ---- tree ----

    /// Make sure `n` nodes can be taken without allocating.
    pub fn reserve(t: *Text, n: usize) Error!void {
        const spare = t.nodes.capacity - t.nodes.items.len + t.free_count;
        if (spare >= n) return;
        if (t.nodes.items.len + n >= std.math.maxInt(u32)) return error.TooLarge;
        try t.nodes.ensureUnusedCapacity(t.gpa, n);
    }

    fn take(t: *Text, p: Piece) u32 {
        // xorshift64*: only balance depends on it.
        t.rng ^= t.rng >> 12;
        t.rng ^= t.rng << 25;
        t.rng ^= t.rng >> 27;
        const node: Node = .{
            .piece = p,
            .pri = @truncate((t.rng *% 0x2545F4914F6CDD1D) >> 32),
            .bytes = p.len,
            .newlines = p.newlines,
        };
        if (t.free != nil) {
            const i = t.free;
            t.free = t.nodes.items[i].left;
            t.free_count -= 1;
            t.nodes.items[i] = node;
            return i;
        }
        // zig-lens-ignore: ASSUME-CAPACITY every change reserves its nodes first (nodesFor)
        t.nodes.appendAssumeCapacity(node);
        return @intCast(t.nodes.items.len - 1);
    }

    fn release(t: *Text, i: u32) void {
        t.nodes.items[i] = .{ .left = t.free };
        t.free = i;
        t.free_count += 1;
    }

    fn pull(t: *Text, i: u32) void {
        const ns = t.nodes.items;
        const n = &ns[i];
        n.bytes = ns[n.left].bytes + n.piece.len + ns[n.right].bytes;
        n.newlines = ns[n.left].newlines + n.piece.newlines + ns[n.right].newlines;
    }

    fn merge(t: *Text, a: u32, b: u32) u32 {
        if (a == nil) return b;
        if (b == nil) return a;
        const ns = t.nodes.items;
        if (ns[a].pri >= ns[b].pri) {
            const r = t.merge(ns[a].right, b);
            ns[a].right = r;
            t.pull(a);
            return a;
        }
        const l = t.merge(a, ns[b].left);
        ns[b].left = l;
        t.pull(b);
        return b;
    }

    /// Split the tree at `off`, cutting the piece that spans it. Takes at most one node.
    fn split(t: *Text, off: u64) [2]u32 {
        const tail = t.cut(off) orelse return t.splitTree(t.root, off);
        const s = t.splitTree(t.root, off);
        return .{ s[0], t.merge(t.take(tail), s[1]) };
    }

    /// If `off` is inside a piece, shorten that piece to end there and return the rest of it.
    fn cut(t: *Text, off: u64) ?Piece {
        const s = t.spanAt(off);
        if (s.bytes.len == 0 or s.start == off) return null;
        const at: u32 = @intCast(off - s.start);
        // Find it once more, taking the tail out of the sums above it.
        var i = t.root;
        var rel = off;
        var parts: ?[2]Piece = null;
        while (parts == null) {
            const n = t.nodes.items[i];
            const before = t.nodes.items[n.left].bytes;
            if (rel < before) {
                i = n.left;
            } else if (rel < before + n.piece.len) {
                parts = t.cutPiece(n.piece, at);
            } else {
                rel -= before + n.piece.len;
                i = n.right;
            }
        }
        const found = i;
        const head, const tail = parts.?;
        i = t.root;
        rel = off;
        while (true) {
            const n = &t.nodes.items[i];
            const before = t.nodes.items[n.left].bytes;
            n.bytes -= tail.len;
            n.newlines -= tail.newlines;
            if (i == found) {
                n.piece = head;
                return tail;
            }
            if (rel < before) {
                i = n.left;
            } else {
                rel -= before + n.piece.len;
                i = n.right;
            }
        }
    }

    /// Split between pieces: `off` is where one starts.
    fn splitTree(t: *Text, i: u32, off: u64) [2]u32 {
        if (i == nil) return .{ nil, nil };
        const n = t.nodes.items[i];
        const before = t.nodes.items[n.left].bytes;
        if (off <= before) {
            const s = t.splitTree(n.left, off);
            t.nodes.items[i].left = s[1];
            t.pull(i);
            return .{ s[0], i };
        }
        const s = t.splitTree(n.right, off - before - n.piece.len);
        t.nodes.items[i].right = s[0];
        t.pull(i);
        return .{ i, s[1] };
    }

    fn putBack(t: *Text, off: u64, tail: Piece) void {
        const s = t.splitTree(t.root, off);
        t.root = t.merge(s[0], t.merge(t.take(tail), s[1]));
    }

    fn cutPiece(t: *const Text, p: Piece, at: u32) [2]Piece {
        const bytes = t.pieceBytes(p);
        const head = if (at <= p.len / 2) countNewlines(bytes[0..at]) else p.newlines - countNewlines(bytes[at..]);
        return .{
            .{ .chunk = p.chunk, .start = p.start, .len = at, .newlines = head },
            .{ .chunk = p.chunk, .start = p.start + at, .len = p.len - at, .newlines = p.newlines - head },
        };
    }

    /// Nodes an insertion of `n` pieces and a deletion can take between them.
    pub fn nodesFor(n: usize) usize {
        return n + 4;
    }

    /// Insert pieces at `off` (at most `len()`). The nodes were reserved.
    pub fn insertPieces(t: *Text, off: u64, pieces: []const Piece) void {
        if (pieces.len == 0) return;
        var rest = pieces;
        var at = off;
        // Typing: the new bytes follow the previous piece's in the same chunk.
        if (off > 0 and t.extend(off, pieces[0])) {
            at += pieces[0].len;
            rest = pieces[1..];
            if (rest.len == 0) return;
        }
        const s = t.split(at);
        var l = s[0];
        for (rest) |p| {
            if (p.len > 0) l = t.merge(l, t.take(p));
        }
        t.root = t.merge(l, s[1]);
    }

    /// Grow the piece that ends at `off` by `p` when `p` continues it in its chunk.
    fn extend(t: *Text, off: u64, p: Piece) bool {
        var i = t.root;
        var o = off;
        while (true) {
            const n = &t.nodes.items[i];
            const before = t.nodes.items[n.left].bytes;
            if (o <= before) {
                i = n.left;
            } else if (o <= before + n.piece.len) {
                if (o != before + n.piece.len) return false;
                const q = n.piece;
                if (q.chunk != p.chunk or q.start + q.len != p.start or q.len + p.len > max_piece) return false;
                break;
            } else {
                o -= before + n.piece.len;
                i = n.right;
            }
            if (i == nil) return false;
        }
        const found = i;
        i = t.root;
        o = off;
        while (true) {
            const n = &t.nodes.items[i];
            const before = t.nodes.items[n.left].bytes;
            n.bytes += p.len;
            n.newlines += p.newlines;
            if (i == found) {
                n.piece.len += p.len;
                n.piece.newlines += p.newlines;
                return true;
            }
            if (o <= before) {
                i = n.left;
            } else {
                o -= before + n.piece.len;
                i = n.right;
            }
        }
    }

    /// Delete `n` bytes at `off`, appending the pieces removed to `out`. On error nothing
    /// changed. Four nodes were reserved.
    pub fn deletePieces(t: *Text, off: u64, n: u64, out: *std.ArrayListUnmanaged(Piece)) Error!void {
        if (n == 0) return;
        // Both cuts first: cutting works on the whole tree.
        if (t.cut(off)) |tail| t.putBack(off, tail);
        if (t.cut(off + n)) |tail| t.putBack(off + n, tail);
        const a = t.splitTree(t.root, off);
        const b = t.splitTree(a[1], n);
        t.collect(b[0], out) catch |e| {
            t.root = t.merge(a[0], t.merge(b[0], b[1]));
            return e;
        };
        t.releaseAll(b[0]);
        t.root = t.merge(a[0], b[1]);
    }

    fn collect(t: *const Text, i: u32, out: *std.ArrayListUnmanaged(Piece)) Error!void {
        if (i == nil) return;
        const n = t.nodes.items[i];
        try t.collect(n.left, out);
        // Neighbours in one chunk become one piece again.
        merged: {
            if (out.items.len > 0) {
                const q = &out.items[out.items.len - 1];
                if (q.chunk == n.piece.chunk and q.start + q.len == n.piece.start and q.len + n.piece.len <= max_piece) {
                    q.len += n.piece.len;
                    q.newlines += n.piece.newlines;
                    break :merged;
                }
            }
            try out.append(t.gpa, n.piece);
        }
        try t.collect(n.right, out);
    }

    /// Delete `n` bytes at `off` without keeping them (undoing an insertion).
    pub fn discard(t: *Text, off: u64, n: u64) void {
        if (n == 0) return;
        // Both cuts first: cutting works on the whole tree.
        if (t.cut(off)) |tail| t.putBack(off, tail);
        if (t.cut(off + n)) |tail| t.putBack(off + n, tail);
        const a = t.splitTree(t.root, off);
        const b = t.splitTree(a[1], n);
        t.releaseAll(b[0]);
        t.root = t.merge(a[0], b[1]);
    }

    fn releaseAll(t: *Text, i: u32) void {
        if (i == nil) return;
        const n = t.nodes.items[i];
        t.releaseAll(n.left);
        t.releaseAll(n.right);
        t.release(i);
    }

    // ---- reading ----

    pub const Span = struct {
        /// Offset of the first byte of `bytes`.
        start: u64,
        bytes: []const u8,
    };

    /// The piece holding the byte at `off`; empty at the end of the text.
    pub fn spanAt(t: *const Text, off: u64) Span {
        var i = t.root;
        var base: u64 = 0;
        while (i != nil) {
            const n = t.nodes.items[i];
            const before = t.nodes.items[n.left].bytes;
            const rel = off - base;
            if (rel < before) {
                i = n.left;
            } else if (rel < before + n.piece.len) {
                return .{ .start = base + before, .bytes = t.pieceBytes(n.piece) };
            } else {
                base += before + n.piece.len;
                i = n.right;
            }
        }
        return .{ .start = t.len(), .bytes = "" };
    }

    pub fn reader(t: *const Text, off: u64) Reader {
        return .{ .text = t, .off = @min(off, t.len()), .span = .{ .start = 0, .bytes = "" } };
    }

    /// Copy the bytes from `off` into `out`; returns how many there were.
    pub fn copy(t: *const Text, off: u64, out: []u8) usize {
        var r = t.reader(off);
        var n: usize = 0;
        while (n < out.len) {
            const s = r.slice();
            if (s.len == 0) break;
            const k = @min(s.len, out.len - n);
            @memcpy(out[n..][0..k], s[0..k]);
            n += k;
            r.off += k;
        }
        return n;
    }

    pub fn dupeRange(t: *const Text, gpa: Allocator, from: u64, to: u64) Error![]u8 {
        const out = try gpa.alloc(u8, std.math.cast(usize, to - from) orelse return error.TooLarge);
        _ = t.copy(from, out);
        return out;
    }

    // ---- lines ----

    /// The line (from 0) that `off` is on: the newlines before it.
    pub fn lineOf(t: *const Text, off: u64) u64 {
        var i = t.root;
        var rel = @min(off, t.len());
        var lines: u64 = 0;
        while (i != nil) {
            const n = t.nodes.items[i];
            const l = t.nodes.items[n.left];
            if (rel < l.bytes) {
                i = n.left;
                continue;
            }
            rel -= l.bytes;
            lines += l.newlines;
            if (rel < n.piece.len) return lines + countNewlines(t.pieceBytes(n.piece)[0..@intCast(rel)]);
            rel -= n.piece.len;
            lines += n.piece.newlines;
            i = n.right;
        }
        return lines;
    }

    /// Where line `line` (from 0) starts, or null past the last line.
    pub fn lineStart(t: *const Text, line: u64) ?u64 {
        if (line == 0) return 0;
        if (line > t.newlines()) return null;
        var i = t.root;
        var want = line;
        var base: u64 = 0;
        while (true) {
            const n = t.nodes.items[i];
            const l = t.nodes.items[n.left];
            if (want <= l.newlines) {
                i = n.left;
                continue;
            }
            want -= l.newlines;
            base += l.bytes;
            if (want <= n.piece.newlines) {
                const s = t.pieceBytes(n.piece);
                var at: usize = 0;
                while (true) {
                    at = std.mem.indexOfScalarPos(u8, s, at, '\n').? + 1;
                    want -= 1;
                    if (want == 0) return base + at;
                }
            }
            want -= n.piece.newlines;
            base += n.piece.len;
            i = n.right;
        }
    }

    /// The start of the line `off` is on.
    pub fn startOfLine(t: *const Text, off: u64) u64 {
        return t.lineStart(t.lineOf(off)).?;
    }

    /// The end of the line `off` is on: where its `\n` or `\r\n` begins, or the end of the text.
    pub fn endOfLine(t: *const Text, off: u64) u64 {
        return t.contentEnd(t.lineOf(off));
    }

    /// Where the text of `line` ends, its line ending left out.
    pub fn contentEnd(t: *const Text, line: u64) u64 {
        const start = t.lineStart(line) orelse return t.len();
        const next = t.lineStart(line + 1) orelse return t.len();
        const nl = next - 1;
        if (nl > start and t.byteAt(nl - 1) == '\r') return nl - 1;
        return nl;
    }

    pub fn byteAt(t: *const Text, off: u64) ?u8 {
        const s = t.spanAt(off);
        if (s.bytes.len == 0) return null;
        return s.bytes[@intCast(off - s.start)];
    }

    // ---- grapheme clusters ----

    /// The cluster boundary after `off`; the end of the text at the end. `off` is a boundary.
    pub fn nextBoundary(t: *const Text, off: u64) u64 {
        var r = t.reader(off);
        return r.nextCluster();
    }

    /// The cluster boundary before `off`, which is a boundary itself or inside a cluster.
    pub fn prevBoundary(t: *const Text, off: u64) u64 {
        if (off == 0) return 0;
        var r = t.reader(off);
        var b = props(r.prev().?);
        // Walk back to a boundary that two neighbours decide by themselves.
        var unsure = false;
        var steps: usize = 0;
        while (r.off > 0) : (steps += 1) {
            const at = r.off;
            const a = props(r.prev().?);
            switch (unicode.pair(a, b)) {
                .boundary => {
                    r.off = at;
                    break;
                },
                .joined => {},
                .depends_on_earlier => unsure = true,
            }
            b = a;
            if (steps >= max_cluster) break;
        }
        if (!unsure) return r.off;
        // Then forwards again, to the last boundary before `off`.
        var last = r.off;
        while (true) {
            const next = r.nextCluster();
            if (next >= off) return last;
            last = next;
        }
    }

    /// Structure checks for tests: sums, heap order, piece bounds. Returns the depth.
    pub fn verify(t: *const Text) !usize {
        if (t.nodes.items[nil].bytes != 0) return error.Corrupt;
        return t.verifyNode(t.root);
    }

    fn verifyNode(t: *const Text, i: u32) !usize {
        if (i == nil) return 0;
        const n = t.nodes.items[i];
        const l = t.nodes.items[n.left];
        const r = t.nodes.items[n.right];
        if (n.piece.len == 0 or n.piece.len > max_piece) return error.Corrupt;
        if (n.piece.newlines != countNewlines(t.pieceBytes(n.piece))) return error.Corrupt;
        if (n.bytes != l.bytes + n.piece.len + r.bytes) return error.Corrupt;
        if (n.newlines != l.newlines + n.piece.newlines + r.newlines) return error.Corrupt;
        if (n.left != nil and l.pri > n.pri) return error.Corrupt;
        if (n.right != nil and r.pri > n.pri) return error.Corrupt;
        return 1 + @max(try t.verifyNode(n.left), try t.verifyNode(n.right));
    }
};

pub fn props(u: utf8.Unit) unicode.Props {
    return if (u.valid) unicode.props(u.cp) else .invalid_byte;
}

/// Reads units forwards and backwards from an offset, remembering the piece it is in. Valid
/// until the text changes.
pub const Reader = struct {
    text: *const Text,
    off: u64,
    span: Text.Span,

    /// The bytes from here to the end of this piece; empty at the end of the text.
    pub fn slice(r: *Reader) []const u8 {
        if (r.off < r.span.start or r.off - r.span.start >= r.span.bytes.len) {
            r.span = r.text.spanAt(r.off);
        }
        return r.span.bytes[@intCast(r.off - r.span.start)..];
    }

    pub fn peek(r: *Reader) ?utf8.Unit {
        const s = r.slice();
        if (s.len == 0) return null;
        if (s[0] < 0x80 or s.len >= 4) return utf8.decode(s);
        // The sequence may continue in the next piece.
        var buf: [4]u8 = undefined;
        return utf8.decode(buf[0..r.text.copy(r.off, &buf)]);
    }

    pub fn next(r: *Reader) ?utf8.Unit {
        const u = r.peek() orelse return null;
        r.off += u.len;
        return u;
    }

    /// The unit before here; moves to its start.
    pub fn prev(r: *Reader) ?utf8.Unit {
        if (r.off == 0) return null;
        if (r.off <= r.span.start or r.off - r.span.start > r.span.bytes.len) {
            r.span = r.text.spanAt(r.off - 1);
        }
        const s = r.span.bytes[0..@intCast(r.off - r.span.start)];
        const u = blk: {
            if (s[s.len - 1] < 0x80 or s.len >= 4) break :blk utf8.decodeLast(s);
            var buf: [4]u8 = undefined;
            const n: usize = @intCast(@min(4, r.off));
            _ = r.text.copy(r.off - n, buf[0..n]);
            break :blk utf8.decodeLast(buf[0..n]);
        };
        r.off -= u.len;
        return u;
    }

    /// Move past the cluster that starts here; returns the new offset.
    pub fn nextCluster(r: *Reader) u64 {
        var b: unicode.Breaker = .{};
        const first = r.next() orelse return r.off;
        _ = b.step(props(first));
        var n: usize = 1;
        while (n < max_cluster) : (n += 1) {
            const u = r.peek() orelse break;
            if (b.step(props(u))) break;
            r.off += u.len;
        }
        return r.off;
    }
};
