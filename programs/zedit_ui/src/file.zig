//! The text and the file it is of: opening, saving, and what is kept for the case that the program
//! or the machine stops. How that is done so that nothing is lost is zedit's (`save`, `journal`).

const std = @import("std");
const core = @import("zedit").core;
const names = @import("zfiles_ui").names;
const fs_mod = core.fs;
const Document = core.Document;
const Journal = core.journal.Journal;

/// The largest text that is opened or made, in bytes.
pub const largest = 64 << 20;

/// Edits are written down this long after the last one, or after the first at the latest.
const quiet_ms = 1000;
const latest_ms = 5000;

pub const Env = struct {
    fs: fs_mod.Fs,
    /// For unsaved text: a folder that is the user's alone. Null: there is none.
    state_dir: ?[]const u8,
    /// Of a new file.
    new_mode: u16 = 0o644,
    seed: u64,
};

pub const Refusal = error{ NotText, TooLargeFile, IsFolder, NotAFile } || fs_mod.Error || error{ OutOfMemory, TooLarge };

pub const File = struct {
    gpa: std.mem.Allocator,
    env: Env,
    doc: Document,
    /// Absolute; null for a text that has no file yet.
    path: ?[]const u8 = null,
    /// The file as it was when last read or written; null: there was none.
    identity: ?fs_mod.Identity = null,
    journal: Journal,
    read_only: bool = false,
    /// The file is another than the one last read or written, or is gone.
    changed: enum { no, yes, gone } = .no,
    found: ?Journal.Found = null,

    first_unkept: ?u64 = null,
    last_edit: u64 = 0,
    kept_revision: u64 = 0,

    /// `self` stays where it is afterwards.
    pub fn init(self: *File, gpa: std.mem.Allocator, env: Env) !void {
        self.* = .{ .gpa = gpa, .env = env, .doc = undefined, .journal = undefined };
        self.doc = try Document.init(gpa, self.random());
        errdefer self.doc.deinit();
        self.journal = try Journal.init(gpa, env.fs, env.state_dir, "", Journal.untitledKey(self.random()));
        self.doc.observer = self.journal.observer();
    }

    /// What is on the disk stays as it is.
    pub fn deinit(self: *File) void {
        self.drop();
        self.doc.deinit();
        self.journal.deinit();
        if (self.path) |p| self.gpa.free(p);
    }

    fn random(self: *File) u64 {
        self.env.seed = self.env.seed *% 0x5851F42D4C957F2D +% 0x14057B7EF767814F;
        return self.env.seed ^ self.env.seed >> 32;
    }

    fn drop(self: *File) void {
        if (self.found) |*f| f.deinit();
        self.found = null;
    }

    /// Two names of one file have one journal.
    fn keyOf(self: *const File, path: []const u8) [32]u8 {
        var b: [fs_mod.max_path]u8 = undefined;
        return Journal.keyFor(fs_mod.resolve(self.env.fs, path, &b) catch path);
    }

    // ---- opening ---------------------------------------------------------------------------

    /// The file at `path` in place of this text, which nobody has changed. One that is not there is
    /// made when it is saved. If it is refused, everything is as it was.
    pub fn open(self: *File, path: []const u8) Refusal!void {
        var got = try self.read(path);
        errdefer got.doc.deinit();
        const own = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(own);
        const j = try Journal.init(self.gpa, self.env.fs, self.env.state_dir, path, self.keyOf(path));
        self.deinit();
        self.* = .{ .gpa = self.gpa, .env = self.env, .doc = got.doc, .path = own, .identity = got.identity, .journal = j, .read_only = got.read_only };
        self.journal.setBase(.{ .size = self.doc.len(), .hash = got.hash });
        self.doc.observer = self.journal.observer();
        self.kept_revision = self.doc.revision;
        if (self.read_only) return;
        // Without this the file itself can still be edited.
        self.found = self.journal.recover(if (got.identity != null) &self.doc else null, got.hash, self.random()) catch null;
    }

    const Got = struct { doc: Document, identity: ?fs_mod.Identity, hash: u64, read_only: bool };

    fn read(self: *File, path: []const u8) Refusal!Got {
        const f = self.env.fs;
        var doc = try Document.init(self.gpa, self.random());
        errdefer doc.deinit();
        const now = f.stat(path) catch |e| switch (e) {
            error.NotFound => {
                if ((try f.stat(fs_mod.dirName(path))).kind != .dir) return error.NotDir;
                return .{ .doc = doc, .identity = null, .hash = core.save.hashText(&doc.text), .read_only = false };
            },
            else => |x| return x,
        };
        // Opening a device may do something, and reading a pipe waits.
        if (now.kind != .file) return if (now.kind == .dir) error.IsFolder else error.NotAFile;
        const h = try f.open(path, .read, 0);
        defer f.close(h) catch {};
        const st = try f.statHandle(h);
        if (st.kind != .file) return error.NotAFile;
        if (st.size > largest) return error.TooLargeFile;
        var hash = core.save.Hash.init(0);
        // A character may begin in one part and end in the next.
        var tail: [4]u8 = undefined;
        var n_tail: usize = 0;
        while (true) {
            const part = try self.gpa.alloc(u8, 1 << 20);
            errdefer self.gpa.free(part);
            var n: usize = 0;
            while (n < part.len) {
                const k = try f.read(h, doc.len() + n, part[n..]);
                if (k == 0) break;
                n += k;
            }
            if (!isText(tail[0..n_tail], part[0..n], n < part.len)) return error.NotText;
            n_tail = cutChar(part[0..n]);
            @memcpy(tail[0..n_tail], part[n - n_tail .. n]);
            const last = n < part.len;
            if (doc.len() + n > largest) return error.TooLargeFile;
            hash.update(part[0..n]);
            if (n == 0) self.gpa.free(part) else try doc.appendLoaded(if (last) try self.gpa.realloc(part, n) else part);
            if (last) break;
        }
        doc.detectNewline();
        return .{ .doc = doc, .identity = st.identity(), .hash = hash.final(), .read_only = !self.writable(path) };
    }

    /// Whether the user may write into it: a file that only its folder would let be replaced is
    /// somebody else's, or protected on purpose.
    fn writable(self: *File, path: []const u8) bool {
        var b: [fs_mod.max_path]u8 = undefined;
        const real = fs_mod.resolve(self.env.fs, path, &b) catch return false;
        const h = self.env.fs.open(real, .write_existing, 0) catch return false;
        self.env.fs.close(h) catch {};
        return true;
    }

    /// Bytes at the end that are the beginning of a character.
    fn cutChar(s: []const u8) usize {
        for (1..@min(4, s.len + 1)) |k| {
            const b = s[s.len - k];
            if (b & 0xc0 == 0x80) continue;
            const n = std.unicode.utf8ByteSequenceLength(b) catch return 0;
            return if (n > k) k else 0;
        }
        return 0;
    }

    fn isText(before: []const u8, part: []const u8, last: bool) bool {
        if (std.mem.indexOfScalar(u8, part, 0) != null) return false;
        var from: usize = 0;
        if (before.len > 0) {
            const n = std.unicode.utf8ByteSequenceLength(before[0]) catch return false;
            from = n - before.len;
            if (from > part.len) return false;
            var c: [4]u8 = undefined;
            @memcpy(c[0..before.len], before);
            @memcpy(c[before.len..n], part[0..from]);
            if (!std.unicode.utf8ValidateSlice(c[0..n])) return false;
        }
        const rest = part[from..];
        return std.unicode.utf8ValidateSlice(rest[0 .. rest.len - if (last) 0 else cutChar(rest)]);
    }

    /// What an earlier window left unsaved, by the name of its file in the state folder. False if
    /// there is nothing to be had of it, or another window has it.
    pub fn openLeft(self: *File, name: []const u8) bool {
        const dir = self.env.state_dir orelse return false;
        if (name.len < 32) return false;
        if (std.mem.startsWith(u8, name, "untitled-")) {
            const j = Journal.init(self.gpa, self.env.fs, dir, "", name[0..32].*) catch return false;
            self.journal.deinit();
            self.journal = j;
            self.doc.observer = self.journal.observer();
            self.found = self.journal.recover(null, 0, self.random()) catch null;
            return self.offers();
        }
        var b: [fs_mod.max_path]u8 = undefined;
        const f = self.env.fs;
        const h = f.open(fs_mod.join(&b, dir, name) catch return false, .read, 0) catch return false;
        const bytes = f.readAll(self.gpa, h, 2 * largest) catch null;
        f.close(h) catch {};
        const text = bytes orelse return false;
        defer self.gpa.free(text);
        const path = core.journal.pathIn(text) orelse return false;
        if (path.len == 0 or path[0] != '/') return false;
        self.open(path) catch return false;
        return self.offers();
    }

    /// There is unsaved text from before to ask about.
    pub fn offers(self: *const File) bool {
        return if (self.found) |f| f.doc != null else false;
    }

    /// The text from before takes the place of this one, unsaved.
    pub fn restore(self: *File) void {
        self.doc.deinit();
        self.doc = self.found.?.doc.?;
        self.found = null;
        self.doc.observer = self.journal.observer();
        self.journal.keepFound(&self.doc);
        self.kept_revision = self.doc.revision;
    }

    pub fn discard(self: *File) void {
        self.journal.discardFound();
        self.drop();
    }

    pub fn leave(self: *File) void {
        self.journal.leaveFound();
        self.drop();
    }

    // ---- keeping what is unsaved -----------------------------------------------------------

    pub fn unsaved(self: *const File) bool {
        return !self.read_only and self.doc.modified();
    }

    /// Milliseconds until `keep` has something to do; null: nothing is waiting.
    pub fn due(self: *const File, now: u64) ?u64 {
        const f = self.first_unkept orelse return null;
        return @min(self.last_edit + quiet_ms, f + latest_ms) -| now;
    }

    /// Call after each change, and when `due` says.
    pub fn keep(self: *File, now: u64) void {
        if (!self.doc.modified() and self.journal.dirty()) {
            // Undone back to what the file has.
            self.journal.clear();
            self.first_unkept = null;
        }
        if (self.doc.revision != self.kept_revision and self.journal.dirty()) {
            self.last_edit = now;
            self.kept_revision = self.doc.revision;
            if (self.first_unkept == null) self.first_unkept = now;
        }
        if (self.due(now) != 0) return;
        self.first_unkept = null;
        self.journal.flush(&self.doc);
        if (self.journal.failure == null) return;
        // Once more later: the disk may have room again.
        self.first_unkept = now;
        self.last_edit = now;
    }

    /// The program is about to end, and nobody can be asked.
    pub fn keepAll(self: *File) void {
        if (self.unsaved()) self.journal.flush(&self.doc);
    }

    /// Nobody wants what is unsaved.
    pub fn forget(self: *File) void {
        self.journal.clear();
        self.first_unkept = null;
    }

    // ---- the file on the disk --------------------------------------------------------------

    /// See whether somebody else has changed it. True: that is new.
    pub fn look(self: *File) bool {
        if (self.changed != .no) return false;
        const want = self.identity orelse return false;
        if (self.env.fs.stat(self.path orelse return false)) |s| {
            if (!s.identity().eql(want)) self.changed = .yes;
        } else |e| {
            if (e == error.NotFound) self.changed = .gone;
        }
        return self.changed != .no;
    }

    /// Take the file as it is now, as an edit that can be undone: then `sel` is selected again.
    pub fn reload(self: *File, sel: core.Selection) Refusal!void {
        var got = try self.read(self.path.?);
        defer got.doc.deinit();
        const new = try got.doc.text.dupeRange(self.gpa, 0, got.doc.len());
        defer self.gpa.free(new);
        self.doc.closeGroup();
        _ = try self.doc.replace(0, self.doc.len(), new, .other, sel, .at(0));
        self.doc.closeGroup();
        self.doc.newline = got.doc.newline;
        self.read_only = got.read_only;
        self.settled(got.identity, got.hash);
    }

    /// The text is what the file has.
    fn settled(self: *File, identity: ?fs_mod.Identity, hash: u64) void {
        self.identity = identity;
        self.changed = .no;
        self.doc.markSaved();
        self.journal.clear();
        self.journal.setBase(.{ .size = self.doc.len(), .hash = hash });
        self.first_unkept = null;
        self.kept_revision = self.doc.revision;
    }

    pub const Saving = struct {
        /// To this file, which is this text's from then on; null: to its own.
        to: ?[]const u8 = null,
        /// Whatever is there now. The user was asked.
        over: bool = false,
    };

    /// Whether `path` has something already that is not this text's own.
    pub fn taken(self: *const File, path: []const u8) bool {
        if (self.path) |p| if (std.mem.eql(u8, p, path)) return false;
        _ = self.env.fs.stat(path) catch return false;
        return true;
    }

    pub fn save(self: *File, how: Saving) (core.save.Error || error{OutOfMemory})!void {
        const other = if (how.to) |t| !(self.path != null and std.mem.eql(u8, t, self.path.?)) else false;
        const path = if (other) how.to.? else self.path.?;
        // Reserved first: nothing may fail once it is saved.
        const own = if (other) try self.gpa.dupe(u8, path) else null;
        errdefer if (own) |o| self.gpa.free(o);
        var j = if (other) try Journal.init(self.gpa, self.env.fs, self.env.state_dir, path, self.keyOf(path)) else null;
        errdefer if (j) |*x| x.deinit();
        const r = try core.save.save(self.env.fs, .{
            .path = path,
            .text = &self.doc.text,
            .expect = if (other) null else self.identity,
            .overwrite = how.over,
            .new_mode = self.env.new_mode,
            .nonce = self.random(),
            .backup = self.journal.backup(),
            .ctx = &self.journal,
            .beforeCommit = saving,
        });
        if (other) {
            self.journal.clear();
            self.journal.deinit();
            self.journal = j.?;
            if (self.path) |p| self.gpa.free(p);
            self.path = own;
            self.read_only = false;
        }
        self.settled(r.identity, r.hash);
    }

    fn saving(ctx: *anyopaque, hash: u64, size: u64) void {
        const j: *Journal = @ptrCast(@alignCast(ctx)); // zig-lens-ignore: NAKED-POINTER-CAST the save's own context
        j.noteSaving(hash, size);
    }
};

/// Why a file was not opened, or not saved, in plain words.
pub fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.NotText => "It is not text, or not in UTF-8.",
        error.TooLargeFile, error.TooLarge => std.fmt.comptimePrint("It is too large: {d} MB is the most.", .{largest >> 20}),
        error.IsFolder => "It is a folder.",
        error.NotAFile, error.NotRegular => "It is not a file.",
        error.NotFound, error.NotDir => "The folder it would be in is not there.",
        error.AccessDenied => "You are not allowed to do that.",
        error.ReadOnly => "This disk cannot be written to.",
        error.NoSpace => "The disk is full.",
        error.NameTooLong => "The name is too long.",
        error.Loop => "Its links lead nowhere.",
        error.OutOfMemory => "There is not enough memory.",
        error.NoSafeWay => "It can only be written over, and no copy could be made first. Save it under another name.",
        error.Damaged => "The disk failed in the middle: the file is damaged. A whole copy of your text is kept.",
        error.Busy => "Another program has it in use.",
        else => "The disk failed: it may be damaged or gone.",
    };
}
