//! A document: the text, its undo history, its line endings, and whether it differs from
//! what was last saved.
//!
//! Every change is a `Change`: at an offset, these pieces went out and those came in. Pieces
//! point at bytes that never change, so undoing the deletion of a gigabyte moves a few
//! thousand descriptors, not the gigabyte. Changes are kept in groups, one per user action;
//! undo and redo work on whole groups.
//!
//! An action either happens completely or not at all: memory is reserved before the text is
//! touched.

const std = @import("std");
const text_mod = @import("text.zig");
const unicode = @import("unicode.zig");

const Allocator = std.mem.Allocator;
const Text = text_mod.Text;
const Piece = text_mod.Piece;
const Pieces = std.ArrayListUnmanaged(Piece);

pub const Error = text_mod.Error;

/// Undo steps kept; the oldest are dropped past this.
pub const max_groups = 100_000;

pub const Newline = enum {
    lf,
    crlf,

    pub fn bytes(n: Newline) []const u8 {
        return switch (n) {
            .lf => "\n",
            .crlf => "\r\n",
        };
    }
};

/// The selection: the cursor is at `head`; the other end is `anchor`.
pub const Selection = struct {
    anchor: u64 = 0,
    head: u64 = 0,

    pub fn at(off: u64) Selection {
        return .{ .anchor = off, .head = off };
    }
    pub fn from(s: Selection) u64 {
        return @min(s.anchor, s.head);
    }
    pub fn to(s: Selection) u64 {
        return @max(s.anchor, s.head);
    }
    pub fn isEmpty(s: Selection) bool {
        return s.anchor == s.head;
    }
};

const Change = struct {
    off: u64,
    removed: []Piece,
    inserted: []Piece,
    removed_len: u64,
    inserted_len: u64,
};

/// What an action was, for merging runs of typing into one undo step.
pub const Kind = enum { typing, erasing, paste, other };

const Group = struct {
    id: u64,
    kind: Kind,
    changes: std.ArrayListUnmanaged(Change) = .empty,
    before: Selection,
    after: Selection,

    fn deinit(g: *Group, gpa: Allocator) void {
        for (g.changes.items) |c| {
            gpa.free(c.removed);
            gpa.free(c.inserted);
        }
        g.changes.deinit(gpa);
    }
};

/// Told of every change to the text, undo and redo included, right after it is made: the
/// recovery journal. The bytes put in are at `off` in the text. Making the same changes to the
/// same starting text gives the same text.
pub const Observer = struct {
    ctx: *anyopaque,
    changed: *const fn (*anyopaque, text: *const Text, off: u64, del: u64, ins: u64, new_group: bool) void,
};

pub const Document = struct {
    gpa: Allocator,
    text: Text,
    groups: std.ArrayListUnmanaged(Group) = .empty,
    /// Groups below this are applied; the rest can be redone.
    applied: usize = 0,
    next_id: u64 = 1,
    /// Identity of the text as last saved or loaded: the id of the last applied group then
    /// (0: none). Ids are never reused, so once that group is dropped nothing matches. Null when
    /// the text never matched a file.
    saved_id: ?u64 = 0,
    /// Id of the newest group dropped from the front of the history.
    base_id: u64 = 0,
    /// The next change may join the last group.
    open: bool = false,
    newline: Newline = .lf,
    /// Changes whenever the text does.
    revision: u64 = 0,
    observer: ?Observer = null,

    pub fn init(gpa: Allocator, seed: u64) Error!Document {
        return .{ .gpa = gpa, .text = try Text.init(gpa, seed) };
    }

    pub fn deinit(d: *Document) void {
        for (d.groups.items) |*g| g.deinit(d.gpa);
        d.groups.deinit(d.gpa);
        d.text.deinit();
        d.* = undefined;
    }

    pub fn len(d: *const Document) u64 {
        return d.text.len();
    }

    /// Append a part of the file being loaded. Not an edit. On error the caller keeps `bytes`.
    pub fn appendLoaded(d: *Document, bytes: []u8) Error!void {
        try d.text.appendOwned(bytes);
        d.revision += 1;
    }

    /// Take the line ending to insert from the first line of the text.
    pub fn detectNewline(d: *Document) void {
        if (d.text.lineStart(1)) |next| {
            d.newline = if (next >= 2 and d.text.byteAt(next - 2) == '\r') .crlf else .lf;
        }
    }

    // ---- editing ----

    fn currentId(d: *const Document) u64 {
        return if (d.applied == 0) d.base_id else d.groups.items[d.applied - 1].id;
    }

    pub fn modified(d: *const Document) bool {
        return d.saved_id == null or d.saved_id.? != d.currentId();
    }

    /// The text is now what is on disk.
    pub fn markSaved(d: *Document) void {
        d.saved_id = d.currentId();
        d.open = false;
    }

    /// The text matches nothing on disk (recovered text, a file that vanished).
    pub fn markUnsaved(d: *Document) void {
        d.saved_id = null;
    }

    /// The next change starts a new undo step.
    pub fn closeGroup(d: *Document) void {
        d.open = false;
    }

    /// Replace `del` bytes at `off` with `ins`, as one undo step or as part of the last one:
    /// typing joins typing, erasing joins erasing, until `closeGroup`. False when there was
    /// nothing to do, and so no step was made.
    pub fn replace(d: *Document, off: u64, del: u64, ins: []const u8, kind: Kind, before: Selection, after: Selection) Error!bool {
        if (del == 0 and ins.len == 0) return false;
        const joins = d.open and kind != .other and d.applied > 0 and
            d.applied == d.groups.items.len and d.groups.items[d.applied - 1].kind == kind;
        try d.apply(off, del, ins, kind, !joins, before, after);
        d.open = true;
        return true;
    }

    /// Make a change an `Observer` was told of.
    pub fn replay(d: *Document, off: u64, del: u64, ins: []const u8, new_group: bool) Error!void {
        try d.apply(off, del, ins, .other, new_group or d.applied == 0, .at(off + del), .at(off + ins.len));
    }

    /// Append a copy of `bytes`, which may be of any length. Not an edit.
    pub fn appendCopy(d: *Document, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            const part = try d.gpa.dupe(u8, rest[0..@min(rest.len, 1 << 20)]);
            errdefer d.gpa.free(part);
            try d.appendLoaded(part);
            rest = rest[part.len..];
        }
    }

    /// Add a change to the group the last `replace` made (one action, many places).
    pub fn replaceMore(d: *Document, off: u64, del: u64, ins: []const u8, after: Selection) Error!void {
        const g = d.groups.items[d.applied - 1];
        try d.apply(off, del, ins, g.kind, false, g.before, after);
    }

    fn apply(d: *Document, off: u64, del: u64, ins: []const u8, kind: Kind, new_group: bool, before: Selection, after: Selection) Error!void {
        std.debug.assert(off + del <= d.len());
        if (del == 0 and ins.len == 0) return;
        const gpa = d.gpa;

        var inserted: Pieces = .empty;
        defer inserted.deinit(gpa);
        try d.text.store(ins, &inserted);
        try d.text.reserve(Text.nodesFor(inserted.items.len));
        try d.groups.ensureUnusedCapacity(gpa, 1);

        // Typing on: the last change grows instead of a new one being added.
        if (!new_group and del == 0 and inserted.items.len == 1) {
            const g = &d.groups.items[d.applied - 1];
            if (g.changes.items.len > 0) {
                const c = &g.changes.items[g.changes.items.len - 1];
                if (c.off + c.inserted_len == off and c.inserted.len > 0) {
                    const q = &c.inserted[c.inserted.len - 1];
                    const p = inserted.items[0];
                    if (q.chunk == p.chunk and q.start + q.len == p.start and q.len + p.len <= text_mod.max_piece) {
                        q.len += p.len;
                        q.newlines += p.newlines;
                        c.inserted_len += p.len;
                        g.after = after;
                        d.text.insertPieces(off, inserted.items);
                        d.revision += 1;
                        d.tell(off, del, ins.len, false);
                        return;
                    }
                }
            }
        }

        const ins_copy = try gpa.dupe(Piece, inserted.items);
        errdefer gpa.free(ins_copy);
        var fresh: Group = .{ .id = d.next_id, .kind = kind, .before = before, .after = after };
        errdefer fresh.deinit(gpa);
        const list = if (new_group) &fresh.changes else &d.groups.items[d.applied - 1].changes;
        try list.ensureUnusedCapacity(gpa, 1);

        var removed: Pieces = .empty;
        defer removed.deinit(gpa);
        try d.text.deletePieces(off, del, &removed);
        const removed_copy = gpa.dupe(Piece, removed.items) catch |e| {
            // Put the text back: the deletion freed at least as many nodes as this takes.
            d.text.insertPieces(off, removed.items);
            return e;
        };

        // Nothing fails from here.
        d.dropRedo();
        d.text.insertPieces(off, ins_copy);
        // zig-lens-ignore: ASSUME-CAPACITY reserved above, before the text changed
        list.appendAssumeCapacity(.{
            .off = off,
            .removed = removed_copy,
            .inserted = ins_copy,
            .removed_len = del,
            .inserted_len = ins.len,
        });
        if (new_group) {
            d.next_id += 1;
            // zig-lens-ignore: ASSUME-CAPACITY reserved at the top of this function
            d.groups.appendAssumeCapacity(fresh);
            d.applied += 1;
            if (d.groups.items.len > max_groups) d.dropOldest(max_groups / 10);
        } else {
            d.groups.items[d.applied - 1].after = after;
        }
        d.revision += 1;
        d.tell(off, del, ins.len, new_group);
    }

    fn tell(d: *const Document, off: u64, del: u64, ins: u64, new_group: bool) void {
        if (d.observer) |o| o.changed(o.ctx, &d.text, off, del, ins, new_group);
    }

    fn dropRedo(d: *Document) void {
        while (d.groups.items.len > d.applied) {
            var g = d.groups.pop().?;
            g.deinit(d.gpa);
        }
    }

    fn dropOldest(d: *Document, n: usize) void {
        for (d.groups.items[0..n]) |*g| {
            d.base_id = g.id;
            g.deinit(d.gpa);
        }
        const rest = d.groups.items.len - n;
        std.mem.copyForwards(Group, d.groups.items[0..rest], d.groups.items[n..]);
        d.groups.shrinkRetainingCapacity(rest);
        d.applied -= n;
    }

    pub fn canUndo(d: *const Document) bool {
        return d.applied > 0;
    }

    pub fn canRedo(d: *const Document) bool {
        return d.applied < d.groups.items.len;
    }

    /// Undo the last action; returns the selection from before it, or null when there is none.
    pub fn undo(d: *Document) Error!?Selection {
        if (!d.canUndo()) return null;
        const g = &d.groups.items[d.applied - 1];
        try d.reserveFor(g);
        var i = g.changes.items.len;
        while (i > 0) {
            i -= 1;
            const c = g.changes.items[i];
            d.text.discard(c.off, c.inserted_len);
            d.text.insertPieces(c.off, c.removed);
            d.tell(c.off, c.inserted_len, c.removed_len, i + 1 == g.changes.items.len);
        }
        d.applied -= 1;
        d.stepped();
        return g.before;
    }

    /// Redo the last undone action; returns the selection from after it.
    pub fn redo(d: *Document) Error!?Selection {
        if (!d.canRedo()) return null;
        const g = &d.groups.items[d.applied];
        try d.reserveFor(g);
        for (g.changes.items, 0..) |c, i| {
            d.text.discard(c.off, c.removed_len);
            d.text.insertPieces(c.off, c.inserted);
            d.tell(c.off, c.removed_len, c.inserted_len, i == 0);
        }
        d.applied += 1;
        d.stepped();
        return g.after;
    }

    fn stepped(d: *Document) void {
        d.open = false;
        d.revision += 1;
    }

    fn reserveFor(d: *Document, g: *const Group) Error!void {
        var n: usize = 0;
        for (g.changes.items) |c| n += Text.nodesFor(@max(c.removed.len, c.inserted.len));
        try d.text.reserve(n);
    }

    // ---- moving ----

    pub fn left(d: *const Document, off: u64) u64 {
        return d.text.prevBoundary(off);
    }

    pub fn right(d: *const Document, off: u64) u64 {
        return d.text.nextBoundary(off);
    }

    const WordClass = enum { space, newline, word, other };

    fn wordClass(u: @import("utf8.zig").Unit) WordClass {
        if (!u.valid) return .other;
        if (u.cp == '\n' or u.cp == '\r') return .newline;
        if (unicode.isSpace(u.cp)) return .space;
        if (unicode.isWord(u.cp)) return .word;
        const g = unicode.props(u.cp).gcb;
        if (g == .extend or g == .zwj or g == .spacing_mark) return .word;
        return .other;
    }

    /// Characters a word movement may cross, so one key press on a hostile file stays quick.
    const max_word_scan = 1 << 20;

    /// The end of the next word: past blanks, then past one run of word (or other) characters.
    pub fn wordRight(d: *const Document, off: u64) u64 {
        var r = d.text.reader(off);
        var seen: ?WordClass = null;
        for (0..max_word_scan) |_| {
            const u = r.peek() orelse break;
            const c = wordClass(u);
            if (seen) |s| {
                if (c != s) break;
            } else if (c == .newline) {
                // A line end is a stop of its own.
                if (r.off == off) return d.right(off);
                break;
            } else if (c != .space) seen = c;
            r.off += u.len;
        }
        return d.snap(r.off, off, true);
    }

    /// The start of the previous word.
    pub fn wordLeft(d: *const Document, off: u64) u64 {
        var r = d.text.reader(off);
        var seen: ?WordClass = null;
        for (0..max_word_scan) |_| {
            const at = r.off;
            const u = r.prev() orelse break;
            const c = wordClass(u);
            if (seen) |s| {
                if (c != s) {
                    r.off = at;
                    break;
                }
            } else if (c == .newline) {
                if (at == off) return d.left(off);
                r.off = at;
                break;
            } else if (c != .space) seen = c;
        }
        return d.snap(r.off, off, false);
    }

    /// The cluster boundary at or before `off` (`up` false) or at or after it.
    fn snap(d: *const Document, off: u64, from: u64, up: bool) u64 {
        if (off == from or off == 0 or off >= d.len()) return off;
        const before = d.left(off);
        const after = d.right(before);
        if (after == off) return off;
        return if (up) after else before;
    }

    /// The word (or run of the same kind) around `off`, for a double click.
    pub fn wordAround(d: *const Document, off: u64) Selection {
        var r = d.text.reader(off);
        const at = r.peek() orelse return .at(off);
        const c = wordClass(at);
        if (c == .newline) return .at(off);
        for (0..max_word_scan) |_| {
            const u = r.peek() orelse break;
            if (wordClass(u) != c) break;
            r.off += u.len;
        }
        const end = r.off;
        r.off = off;
        for (0..max_word_scan) |_| {
            const here = r.off;
            const u = r.prev() orelse break;
            if (wordClass(u) != c) {
                r.off = here;
                break;
            }
        }
        return .{ .anchor = r.off, .head = end };
    }
};
