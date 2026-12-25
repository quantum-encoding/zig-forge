//! Recovery: what was typed since the last save survives a crash.
//!
//! While a file has unsaved changes, a journal in the recovery directory holds every edit.
//! It starts with a base: the text itself when that is small, or the size and hash of the file
//! when it is not. Each record carries its length and a checksum, so a journal cut short by a
//! crash is good up to the cut. Replaying the records on the base gives the unsaved text back.
//!
//! The journal of one file is locked while an editor has it open, so a second editor neither
//! writes to it nor offers it for recovery.
//!
//! A file being written in place is copied whole beside its journal first (`Backup`).
//!
//! Everything read back is checked: a damaged or hostile journal ends early or is refused.

const std = @import("std");
const fs_mod = @import("fs.zig");
const save = @import("save.zig");
const document = @import("document.zig");
const text_mod = @import("text.zig");

const Allocator = std.mem.Allocator;
const Fs = fs_mod.Fs;
const Document = document.Document;
const Hash = save.Hash;

const journal_magic = "zedit journal 1\n";
const backup_magic = "zedit backup 1\n\n";
/// A base up to this size is kept whole, so recovery does not depend on the file.
pub const max_embedded = 4 << 20;
/// Largest journal or backup read back.
const max_read = 1 << 31;
/// Slots for one file: more than one only when several editors have it open.
const slots = 8;
/// A journal this much larger than the text is started afresh.
const compact_at = 16 << 20;
/// One change that puts in more than this (undoing a huge deletion) is not copied into the
/// journal; the next flush writes the whole text instead, if it still differs from the file.
const max_change = 16 << 20;

const Tag = enum(u8) { base = 1, replace = 2, saved = 3 };

const Header = struct {
    len: u32,
    sum: u32,

    const size = 8;
};

fn checksum(bytes: []const u8) u32 {
    return @truncate(Hash.hash(0, bytes));
}

/// Fixed-size little-endian integers and strings, bounds checked.
const Cursor = struct {
    b: []const u8,

    fn int(c: *Cursor, comptime T: type) error{Corrupt}!T {
        const n = @sizeOf(T);
        if (c.b.len < n) return error.Corrupt;
        defer c.b = c.b[n..];
        return std.mem.readInt(T, c.b[0..n], .little);
    }

    fn bytes(c: *Cursor, n: usize) error{Corrupt}![]const u8 {
        if (c.b.len < n) return error.Corrupt;
        defer c.b = c.b[n..];
        return c.b[0..n];
    }
};

/// The text a journal starts from.
pub const Base = struct {
    size: u64,
    hash: u64,
};

pub const Journal = struct {
    gpa: Allocator,
    fs: Fs,
    /// The recovery directory; null when there is none, and then nothing is recorded.
    dir: ?[]const u8,
    /// Names this file's journal: a hash of its path, or a random name for a new file.
    key: [32]u8,
    /// The file's path, for showing; empty for a text with no name.
    path: []const u8,
    slot: u8 = 0,
    file: ?fs_mod.Handle = null,
    /// Bytes in the journal file.
    size: u64 = 0,
    /// Records not yet written.
    pending: std.ArrayListUnmanaged(u8) = .empty,
    base: Base = .{ .size = 0, .hash = 0 },
    /// Bytes already pending were lost to lack of memory; only a fresh start helps.
    broken: bool = false,
    /// The file holds something else and must be started afresh.
    stale: bool = false,
    /// Lock on something found that the user wants to decide about later.
    held: ?fs_mod.Handle = null,
    /// Number of the file `lost_base` edits were put in.
    lost: u8 = 0,
    /// A text up to this size is kept whole at the start of its journal.
    embed_limit: u64 = max_embedded,
    /// Another editor had this file's journal when we looked.
    in_use: bool = false,
    /// Why nothing is being recorded, for the status line.
    failure: ?fs_mod.Error = null,

    pub fn init(gpa: Allocator, fs: Fs, dir: ?[]const u8, path: []const u8, key: [32]u8) Allocator.Error!Journal {
        return .{ .gpa = gpa, .fs = fs, .dir = dir, .path = try gpa.dupe(u8, path), .key = key };
    }

    /// Leaves the file on disk as it is.
    pub fn deinit(j: *Journal) void {
        if (j.file) |h| j.fs.close(h) catch {};
        if (j.held) |h| j.fs.close(h) catch {};
        j.pending.deinit(j.gpa);
        j.gpa.free(j.path);
        j.* = undefined;
    }

    pub fn keyFor(path: []const u8) [32]u8 {
        var d: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(path, &d, .{});
        return std.fmt.bytesToHex(d[0..16].*, .lower);
    }

    pub fn untitledKey(nonce: u64) [32]u8 {
        var out: [32]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "untitled-{x:0>16}-------", .{nonce}) catch {};
        return out;
    }

    pub fn observer(j: *Journal) document.Observer {
        return .{ .ctx = j, .changed = changed };
    }

    fn changed(ctx: *anyopaque, text: *const text_mod.Text, off: u64, del: u64, ins: u64, new_group: bool) void {
        const j: *Journal = @ptrCast(@alignCast(ctx)); // zig-lens-ignore: NAKED-POINTER-CAST the observer's own context
        if (j.dir == null or j.broken) return;
        if (ins > max_change) {
            j.pending.clearRetainingCapacity();
            j.broken = true;
            return;
        }
        var fixed: [17]u8 = undefined;
        std.mem.writeInt(u64, fixed[0..8], off, .little);
        std.mem.writeInt(u64, fixed[8..16], del, .little);
        fixed[16] = @intFromBool(new_group);
        const start = j.pending.items.len;
        j.recordChange(&fixed, text, off, ins) catch {
            j.pending.items.len = start;
            j.broken = true;
        };
    }

    fn recordChange(j: *Journal, fixed: []const u8, text: *const text_mod.Text, off: u64, ins: u64) error{ OutOfMemory, TooLarge }!void {
        const n = std.math.cast(u32, ins +| (1 + fixed.len)) orelse return error.TooLarge;
        const start = j.pending.items.len;
        const dst = try j.pending.addManyAsSlice(j.gpa, Header.size + n);
        const body = dst[Header.size..];
        body[0] = @backingInt(Tag.replace);
        @memcpy(body[1..][0..fixed.len], fixed);
        _ = text.copy(off, body[1 + fixed.len ..]);
        std.mem.writeInt(u32, j.pending.items[start..][0..4], n, .little);
        std.mem.writeInt(u32, j.pending.items[start + 4 ..][0..4], checksum(body), .little);
    }

    fn record(j: *Journal, tag: Tag, parts: []const []const u8) void {
        if (j.dir == null or j.broken) return;
        appendRecord(j.gpa, &j.pending, tag, parts) catch {
            j.broken = true;
        };
    }

    fn appendRecord(gpa: Allocator, out: *std.ArrayListUnmanaged(u8), tag: Tag, parts: []const []const u8) error{ OutOfMemory, TooLarge }!void {
        var n: usize = 1;
        for (parts) |p| n += p.len;
        const len = std.math.cast(u32, n) orelse return error.TooLarge;
        const start = out.items.len;
        try out.ensureUnusedCapacity(gpa, Header.size + n);
        out.items.len += Header.size;
        const body = out.items.len;
        errdefer out.items.len = start;
        try out.append(gpa, @backingInt(tag));
        for (parts) |p| try out.appendSlice(gpa, p);
        std.mem.writeInt(u32, out.items[start..][0..4], len, .little);
        std.mem.writeInt(u32, out.items[start + 4 ..][0..4], checksum(out.items[body..]), .little);
    }

    /// The text now equals a file of this size and hash: forget the edits so far.
    pub fn setBase(j: *Journal, base: Base) void {
        j.base = base;
        j.pending.clearRetainingCapacity();
        j.broken = false;
    }

    /// Something is waiting to be written.
    pub fn dirty(j: *const Journal) bool {
        return j.dir != null and (j.pending.items.len > 0 or j.broken);
    }

    /// Write what is pending and make it durable. `d` is the text as it is now.
    pub fn flush(j: *Journal, d: *const Document) void {
        if (!j.dirty()) return;
        j.failure = null;
        j.flushInner(d) catch |e| {
            j.failure = switch (e) {
                error.OutOfMemory, error.TooLarge => error.NoSpace,
                else => |other| other,
            };
        };
    }

    const FlushError = fs_mod.Error || error{ OutOfMemory, TooLarge };

    fn flushInner(j: *Journal, d: *const Document) FlushError!void {
        const too_long = j.size + j.pending.items.len > compact_at + 2 * d.len();
        if (j.file == null or j.broken or j.stale or too_long) {
            // A small text goes in whole, as it is now: nothing before it is needed. A large
            // one is the file on disk plus the edits recorded so far, unless some were lost.
            const whole = d.len() <= j.embed_limit or j.broken or j.file != null;
            return j.begin(d, whole);
        }
        try j.fs.writeAll(j.file.?, j.size, j.pending.items);
        try j.fs.sync(j.file.?);
        j.size += j.pending.items.len;
        j.pending.clearRetainingCapacity();
    }

    fn name(j: *const Journal, buf: *[fs_mod.max_path]u8, slot: u8, ext: []const u8) fs_mod.Error![]u8 {
        var n: [64]u8 = undefined;
        const file = std.fmt.bufPrint(&n, "{s}-{d}{s}", .{ &j.key, slot, ext }) catch return error.NameTooLong;
        return fs_mod.join(buf, j.dir.?, file);
    }

    /// Take a slot nobody else holds, so that this journal's file is ours.
    fn claim(j: *Journal) fs_mod.Error!void {
        if (j.file != null) return;
        var buf: [fs_mod.max_path]u8 = undefined;
        for (0..slots) |i| {
            const h = try j.fs.open(try j.name(&buf, @intCast(i), ".journal"), .read_write, 0o600);
            j.fs.lock(h) catch |e| {
                j.fs.close(h) catch {};
                if (e == error.Locked) continue;
                return e;
            };
            j.slot = @intCast(i);
            j.file = h;
            return;
        }
        return error.Locked;
    }

    /// Start the journal's file afresh, in place of any before it.
    fn begin(j: *Journal, d: *const Document, whole: bool) FlushError!void {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(j.gpa);
        try out.appendSlice(j.gpa, journal_magic);
        var fixed: [22]u8 = undefined;
        fixed[0] = @intFromBool(whole);
        fixed[1] = @intFromBool(d.newline == .crlf);
        std.mem.writeInt(u64, fixed[2..10], j.base.size, .little);
        std.mem.writeInt(u64, fixed[10..18], j.base.hash, .little);
        std.mem.writeInt(u32, fixed[18..22], std.math.cast(u32, j.path.len) orelse return error.TooLarge, .little);
        const text_len: u64 = if (whole) d.len() else 0;
        const len = std.math.cast(u32, 1 + fixed.len + j.path.len + text_len) orelse return error.TooLarge;
        // The record's checksum covers the text, which is written straight from the buffer.
        var sum = Hash.init(0);
        for ([_][]const u8{ &.{@backingInt(Tag.base)}, &fixed, j.path }) |part| sum.update(part);
        if (whole) {
            var r = d.text.reader(0);
            while (true) {
                const s = r.slice();
                if (s.len == 0) break;
                sum.update(s);
                r.off += s.len;
            }
        }
        var head: [Header.size]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], len, .little);
        std.mem.writeInt(u32, head[4..8], @truncate(sum.final()), .little);
        for ([_][]const u8{ &head, &.{@backingInt(Tag.base)}, &fixed, j.path }) |part| try out.appendSlice(j.gpa, part);
        const after: []const u8 = if (whole) "" else j.pending.items;

        // A new file renamed over the old: the old records are good until the new are durable.
        const first = j.file == null;
        try j.claim();
        var final_buf: [fs_mod.max_path]u8 = undefined;
        const final = try j.name(&final_buf, j.slot, ".journal");
        if (first and (try j.fs.statHandle(j.file.?)).size == 0) {
            try writeStart(j.fs, j.file.?, out.items, if (whole) &d.text else null, after);
        } else {
            var temp_buf: [fs_mod.max_path]u8 = undefined;
            const temp = try j.name(&temp_buf, j.slot, ".new");
            // One left by a crash holds nothing the journal does not.
            j.fs.unlink(temp) catch {};
            const h = try j.fs.open(temp, .read_write, 0o600);
            errdefer j.fs.close(h) catch {};
            try j.fs.lock(h);
            try j.fs.truncate(h, 0);
            try writeStart(j.fs, h, out.items, if (whole) &d.text else null, after);
            try j.fs.rename(temp, final);
            j.fs.close(j.file.?) catch {};
            j.file = h;
        }
        // Until its name is durable the journal does not count: begin again next time.
        j.stale = true;
        j.fs.syncDir(j.dir.?) catch |e| if (e != error.Unsupported) return e;
        j.stale = false;
        j.size = out.items.len + text_len + after.len;
        j.pending.clearRetainingCapacity();
        j.broken = false;
        j.stale = false;
    }

    fn writeStart(f: Fs, h: fs_mod.Handle, head: []const u8, text: ?*const text_mod.Text, after: []const u8) fs_mod.Error!void {
        try f.writeAll(h, 0, head);
        if (text) |t| try save.writeRange(f, h, head.len, t, 0, t.len(), null);
        try f.writeAll(h, head.len, after);
        try f.sync(h);
    }

    /// The file is about to become the text as it is now. If the journal outlives the save by
    /// a crash, this record says its edits are already in the file.
    pub fn noteSaving(j: *Journal, hash: u64, size: u64) void {
        if (j.file == null or j.stale) return;
        var fixed: [16]u8 = undefined;
        std.mem.writeInt(u64, fixed[0..8], size, .little);
        std.mem.writeInt(u64, fixed[8..16], hash, .little);
        j.record(.saved, &.{&fixed});
        if (j.broken) return;
        j.fs.writeAll(j.file.?, j.size, j.pending.items) catch return;
        j.fs.sync(j.file.?) catch return;
        j.size += j.pending.items.len;
        j.pending.clearRetainingCapacity();
    }

    /// Nothing is unsaved any more: remove the journal.
    pub fn clear(j: *Journal) void {
        j.pending.clearRetainingCapacity();
        j.broken = false;
        const h = j.file orelse return;
        // Emptied first: an empty journal means nothing even if it cannot be removed.
        j.fs.truncate(h, 0) catch {};
        var buf: [fs_mod.max_path]u8 = undefined;
        if (j.name(&buf, j.slot, ".journal")) |p| j.fs.unlink(p) catch {} else |_| {}
        j.fs.close(h) catch {};
        j.file = null;
        j.size = 0;
        j.stale = false;
    }

    // ---- a copy for writing in place ----

    pub fn backup(j: *Journal) ?save.Backup {
        if (j.dir == null) return null;
        return .{ .ctx = j, .keep = keepBackup, .drop = dropBackup };
    }

    fn keepBackup(ctx: *anyopaque, text: *const text_mod.Text) fs_mod.Error!void {
        const j: *Journal = @ptrCast(@alignCast(ctx)); // zig-lens-ignore: NAKED-POINTER-CAST the backup's own context
        try j.claim();
        var temp_buf: [fs_mod.max_path]u8 = undefined;
        var final_buf: [fs_mod.max_path]u8 = undefined;
        const temp = try j.name(&temp_buf, j.slot, ".copying");
        const final = try j.name(&final_buf, j.slot, ".backup");
        j.fs.unlink(temp) catch {};
        const h = try j.fs.open(temp, .read_write, 0o600);
        var opened = true;
        errdefer {
            if (opened) j.fs.close(h) catch {};
            j.fs.unlink(temp) catch {};
        }
        try j.fs.truncate(h, 0);
        // The text first, at the front; then what describes it, at the end.
        var hash = Hash.init(0);
        try save.writeNew(j.fs, h, text, &hash);
        var tail: [32]u8 = undefined;
        std.mem.writeInt(u64, tail[0..8], text.len(), .little);
        std.mem.writeInt(u64, tail[8..16], hash.final(), .little);
        tail[16..32].* = backup_magic.*;
        try j.fs.writeAll(h, text.len(), &tail);
        try j.fs.sync(h);
        opened = false;
        try j.fs.close(h);
        try j.fs.rename(temp, final);
        // Without this the copy might not be there when it is needed.
        try j.fs.syncDir(j.dir.?);
    }

    fn dropBackup(ctx: *anyopaque) void {
        const j: *Journal = @ptrCast(@alignCast(ctx)); // zig-lens-ignore: NAKED-POINTER-CAST the backup's own context
        var buf: [fs_mod.max_path]u8 = undefined;
        const p = j.name(&buf, j.slot, ".backup") catch return;
        removeFile(j.fs, p);
    }

    // ---- recovery ----

    /// What an earlier editor left for this file.
    pub const Found = struct {
        slot: u8,
        how: enum {
            /// The unsaved text can be rebuilt.
            edits,
            /// A save in place was cut short; this is the whole text it was writing.
            backup,
            /// There are edits, but the file they belong to has changed since.
            lost_base,
        },
        /// The unsaved text; empty for `lost_base`.
        doc: ?Document,

        pub fn deinit(f: *Found) void {
            if (f.doc) |*d| d.deinit();
            f.* = undefined;
        }
    };

    /// Look for unsaved text left behind, given the file as it is now (`file`, with its hash;
    /// null when it does not exist). Takes the lock of what it finds. Files that turn out to
    /// hold nothing new are removed.
    pub fn recover(j: *Journal, file: ?*const Document, file_hash: u64, seed: u64) FlushError!?Found {
        if (j.dir == null or j.file != null) return null;
        for (0..slots) |i| {
            const slot: u8 = @intCast(i);
            if (try j.recoverSlot(slot, file, file_hash, seed)) |f| {
                j.slot = slot;
                return f;
            }
        }
        return null;
    }

    fn recoverSlot(j: *Journal, slot: u8, file: ?*const Document, file_hash: u64, seed: u64) FlushError!?Found {
        var jb: [fs_mod.max_path]u8 = undefined;
        var bb: [fs_mod.max_path]u8 = undefined;
        const jpath = try j.name(&jb, slot, ".journal");
        const bpath = try j.name(&bb, slot, ".backup");
        const has_journal = exists(j.fs, jpath);
        const has_backup = exists(j.fs, bpath);
        if (!has_journal and !has_backup) return null;

        const h = try j.fs.open(jpath, .read_write, 0o600);
        var keep = false;
        defer if (!keep) j.fs.close(h) catch {};
        j.fs.lock(h) catch |e| {
            if (e != error.Locked) return e;
            j.in_use = true;
            return null;
        };

        if (has_backup) {
            if (try j.readBackup(bpath, seed)) |found| {
                var d = found;
                const same = if (file) |f| f.len() == d.len() and save.hashText(&d.text) == file_hash else false;
                if (!same) {
                    keep = true;
                    j.adopt(h);
                    return .{ .slot = slot, .how = .backup, .doc = d };
                }
                d.deinit();
            }
            removeFile(j.fs, bpath);
        }
        const bytes = j.fs.readAll(j.gpa, h, max_read) catch |e| switch (e) {
            error.TooLarge => return try j.setAside(slot, jpath),
            else => |other| return other,
        };
        defer j.gpa.free(bytes);
        const r = try replay(j.gpa, bytes, file, file_hash, seed);
        switch (r) {
            .nothing => {
                j.fs.truncate(h, 0) catch {};
                removeFile(j.fs, jpath);
                return null;
            },
            .lost_base => return try j.setAside(slot, jpath),
            .text => |d| {
                keep = true;
                j.adopt(h);
                return .{ .slot = slot, .how = .edits, .doc = d };
            },
        }
    }

    /// Edits that fit no text we have: keep them under another name, out of our own way.
    fn setAside(j: *Journal, slot: u8, path: []const u8) FlushError!Found {
        var buf: [fs_mod.max_path]u8 = undefined;
        j.slot = slot;
        // Never over an earlier one.
        while (j.lost < 99 and exists(j.fs, j.lostPath(&buf))) j.lost += 1;
        try j.fs.rename(path, j.lostPath(&buf));
        return .{ .slot = slot, .how = .lost_base, .doc = null };
    }

    /// Where `lost_base` edits were put.
    pub fn lostPath(j: *const Journal, buf: *[fs_mod.max_path]u8) []const u8 {
        var ext: [16]u8 = undefined;
        const e = std.fmt.bufPrint(&ext, ".lost{d}", .{j.lost}) catch return "";
        return j.name(buf, j.slot, e) catch "";
    }

    /// Hold the lock of a journal found, until the user has said what to do with it.
    fn adopt(j: *Journal, h: fs_mod.Handle) void {
        j.file = h;
        j.stale = true;
    }

    /// The user does not want what `recover` found.
    pub fn discardFound(j: *Journal) void {
        dropBackup(j);
        j.clear();
    }

    /// The user wants neither to use nor to lose it now: leave it for the next time, and
    /// record in another slot (its lock is kept, so `claim` passes it by).
    pub fn leaveFound(j: *Journal) void {
        j.held = j.file;
        j.file = null;
        j.size = 0;
        j.stale = false;
    }

    /// The recovered text is in the editor and unsaved: record it anew, then let go of the
    /// copy it came from.
    pub fn keepFound(j: *Journal, d: *const Document) void {
        j.broken = true;
        j.flush(d);
        if (j.failure == null) dropBackup(j);
    }

    fn readBackup(j: *Journal, path: []const u8, seed: u64) FlushError!?Document {
        const h = j.fs.open(path, .read, 0) catch return null;
        defer j.fs.close(h) catch {};
        const bytes = j.fs.readAll(j.gpa, h, max_read) catch |e| switch (e) {
            error.TooLarge => return null,
            else => |other| return other,
        };
        defer j.gpa.free(bytes);
        if (bytes.len < 32) return null;
        const tail = bytes[bytes.len - 32 ..];
        const n = bytes.len - 32;
        if (!std.mem.eql(u8, tail[16..], backup_magic)) return null;
        if (std.mem.readInt(u64, tail[0..8], .little) != n) return null;
        if (std.mem.readInt(u64, tail[8..16], .little) != Hash.hash(0, bytes[0..n])) return null;
        var d = try Document.init(j.gpa, seed);
        errdefer d.deinit();
        try d.appendCopy(bytes[0..n]);
        d.detectNewline();
        d.markUnsaved();
        return d;
    }
};

fn exists(f: Fs, path: []const u8) bool {
    _ = f.stat(path) catch return false;
    return true;
}

/// Remove a file of ours; where that is not allowed, at least empty it.
fn removeFile(f: Fs, path: []const u8) void {
    f.unlink(path) catch {
        const h = f.open(path, .write_existing, 0) catch return;
        f.truncate(h, 0) catch {};
        f.close(h) catch {};
    };
}

pub const Replayed = union(enum) {
    /// No edits, or edits that are already in the file.
    nothing,
    /// The file is not the one the edits belong to.
    lost_base,
    text: Document,
};

/// Rebuild the text a journal describes. `file` is the file as it is now.
pub fn replay(gpa: Allocator, bytes: []const u8, file: ?*const Document, file_hash: u64, seed: u64) error{ OutOfMemory, TooLarge }!Replayed {
    if (!std.mem.startsWith(u8, bytes, journal_magic)) return .nothing;
    var rest: Cursor = .{ .b = bytes[journal_magic.len..] };
    var doc: ?Document = null;
    errdefer if (doc) |*d| d.deinit();
    var edits: usize = 0;
    var in_file = false;

    const first = nextRecord(&rest) orelse return .nothing;
    if (first.tag != .base) return .nothing;
    var c: Cursor = .{ .b = first.body };
    const base = readBase(&c) catch return .nothing;
    const file_size = if (file) |f| f.len() else 0;
    const base_is_file = file != null and base.size == file_size and base.hash == file_hash;
    if (base.whole) {
        doc = try Document.init(gpa, seed);
        try doc.?.appendCopy(c.b);
        // A whole text in a journal is itself unsaved.
        edits = 1;
    } else if (base_is_file) {
        doc = try copyOf(gpa, file.?, seed);
    }
    if (doc) |*d| d.newline = if (base.crlf) .crlf else .lf;

    while (nextRecord(&rest)) |r| {
        var b: Cursor = .{ .b = r.body };
        switch (r.tag) {
            .base => break,
            .replace => {
                const op = readReplace(&b) catch break;
                if (doc) |*d| {
                    if (op.off > d.len() or op.del > d.len() - op.off) break;
                    try d.replay(op.off, op.del, b.b, op.new_group);
                }
                edits += 1;
                in_file = false;
            },
            .saved => {
                const size = b.int(u64) catch break;
                const hash = b.int(u64) catch break;
                if (file != null and size == file_size and hash == file_hash) {
                    // The save happened: what follows is on top of the file as it is.
                    if (doc == null) doc = try copyOf(gpa, file.?, seed);
                    in_file = true;
                }
            },
        }
    }
    if (doc) |*d| {
        const same = in_file or edits == 0 or
            (file != null and d.len() == file_size and save.hashText(&d.text) == file_hash);
        if (same) {
            d.deinit();
            doc = null;
            return .nothing;
        }
        d.closeGroup();
        d.markUnsaved();
        return .{ .text = d.* };
    }
    return if (edits == 0) .nothing else .lost_base;
}

fn copyOf(gpa: Allocator, src: *const Document, seed: u64) error{ OutOfMemory, TooLarge }!Document {
    var d = try Document.init(gpa, seed);
    errdefer d.deinit();
    var at: u64 = 0;
    while (at < src.len()) {
        const n = @min(src.len() - at, 1 << 20);
        const part = try src.text.dupeRange(gpa, at, at + n);
        errdefer gpa.free(part);
        try d.appendLoaded(part);
        at += n;
    }
    return d;
}

const Record = struct { tag: Tag, body: []const u8 };

/// The next whole, undamaged record, or null.
fn nextRecord(c: *Cursor) ?Record {
    const len = c.int(u32) catch return null;
    const sum = c.int(u32) catch return null;
    if (len == 0) return null;
    const body = c.bytes(len) catch return null;
    if (checksum(body) != sum) return null;
    const tag = std.enums.fromInt(Tag, body[0]) orelse return null;
    return .{ .tag = tag, .body = body[1..] };
}

const BaseRecord = struct { whole: bool, crlf: bool, size: u64, hash: u64, path: []const u8 };

/// Leaves the embedded text in `c`.
fn readBase(c: *Cursor) error{Corrupt}!BaseRecord {
    const whole = try c.int(u8) != 0;
    const crlf = try c.int(u8) != 0;
    const size = try c.int(u64);
    const hash = try c.int(u64);
    const path = try c.bytes(try c.int(u32));
    return .{ .whole = whole, .crlf = crlf, .size = size, .hash = hash, .path = path };
}

const Replace = struct { off: u64, del: u64, new_group: bool };

fn readReplace(c: *Cursor) error{Corrupt}!Replace {
    return .{
        .off = try c.int(u64),
        .del = try c.int(u64),
        .new_group = try c.int(u8) != 0,
    };
}

/// The path recorded in a journal, for listing what can be recovered.
pub fn pathIn(bytes: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, bytes, journal_magic)) return null;
    var c: Cursor = .{ .b = bytes[journal_magic.len..] };
    const r = nextRecord(&c) orelse return null;
    if (r.tag != .base) return null;
    var b: Cursor = .{ .b = r.body };
    return (readBase(&b) catch return null).path;
}
