//! The editor: open texts, what keys and the mouse do, the prompts, and drawing it all into a
//! `zig_tui` buffer. It knows nothing of terminals or the operating system: events come in,
//! `draw` fills a buffer, `out` collects bytes for the terminal (OSC 52), and files go
//! through `Env.fs`.
//!
//! Slow work (loading, searching, replacing) is done in slices by `work`, between events.

const std = @import("std");
const tui = @import("zig_tui");
const core = @import("core.zig");
const view = @import("view.zig");
const help_text = @embedFile("help.txt");

const Allocator = std.mem.Allocator;
const Document = core.Document;
const Selection = core.Selection;
const Journal = core.journal.Journal;
const Regex = core.regex.Regex;
const fs_mod = core.fs;
const save_mod = core.save;
const syntax = core.syntax;
const Style = tui.Style;
const Color = tui.Color;

/// What the editor is given.
pub const Env = struct {
    fs: fs_mod.Fs,
    /// Where recovery files go; null when there is no such place.
    state_dir: ?[]const u8,
    cwd: []const u8,
    new_mode: u16 = 0o644,
    seed: u64,
    tab_width: u8 = 8,
    mouse: bool = true,
    line_numbers: bool = true,
};

/// Bytes handled between two looks at the keyboard.
const slice_bytes = 4 << 20;
const load_chunk = 1 << 20;
/// Unsaved edits are recorded this long after the last one, or after the first at the latest.
const record_idle_ms = 1000;
const record_latest_ms = 5000;
const disk_check_ms = 2000;
const double_click_ms = 400;
/// Terminals drop or cut longer OSC 52 strings.
const max_osc52 = 74_994;
const max_input = 4096;

const Loader = struct {
    h: fs_mod.Handle,
    off: u64 = 0,
    hash: core.save.Hash,
    before: fs_mod.Stat,
};

const Row = struct {
    line: u64,
    /// Where drawing begins, and the column of its line that is.
    off: u64,
    col: u64,
    end: u64,
};

pub const Tab = struct {
    doc: Document,
    /// Absolute; null for a text without a file.
    path: ?[]const u8 = null,
    /// The name to show, already safe to print.
    title: []const u8,
    identity: ?fs_mod.Identity = null,
    journal: Journal,
    loader: ?Loader = null,
    /// Not to be edited: the help, or a file that could not be read whole.
    read_only: bool = false,
    sel: Selection = .{},
    /// Column up and down movement aims for.
    goal: ?u64 = null,
    /// Selecting without Shift (Alt+A).
    marking: bool = false,
    top: u64 = 0,
    left: u64 = 0,
    /// Where the cursor's row begins when its column is too far along to count.
    far_left: u64 = 0,
    /// The view was moved on its own; it stays until the cursor moves.
    scrolled: bool = false,
    disk_changed: bool = false,
    first_unrecorded: ?u64 = null,
    last_edit: u64 = 0,
    recorded_revision: u64 = 0,
    colours: syntax.Highlighter = .{},
    indent: syntax.Indent = .{},

    fn observer(t: *Tab) core.document.Observer {
        return .{ .ctx = t, .changed = changed };
    }

    /// Every change of the text passes here: to the journal, and to the colours.
    fn changed(ctx: *anyopaque, text: *const core.Text, off: u64, del: u64, ins: u64, new_group: bool) void {
        const t: *Tab = @ptrCast(@alignCast(ctx)); // zig-lens-ignore: NAKED-POINTER-CAST the observer's own context
        t.colours.changed(text.lineOf(off));
        const j = t.journal.observer();
        j.changed(j.ctx, text, off, del, ins, new_group);
    }

    /// Work out the language and the indentation from the name and the text.
    fn study(t: *Tab) void {
        var first: [128]u8 = undefined;
        const n = t.doc.text.copy(0, first[0..@intCast(@min(first.len, t.doc.text.contentEnd(0)))]);
        t.colours.setLanguage(syntax.detect(t.path orelse "", first[0..n]));
        t.indent = syntax.detectIndent(&t.doc.text, t.colours.lang);
    }

    fn line(t: *const Tab) u64 {
        return t.doc.text.lineOf(t.sel.head);
    }
};

const Question = enum { close, quit, overwrite_changed, overwrite_existing, write_protected, no_copy, recover, replace_this };

const Ask = enum { open, save_as, find, replace_find, replace_with, go_to };

const Input = struct {
    ask: Ask,
    text: std.ArrayListUnmanaged(u8) = .empty,
    at: usize = 0,
};

const Mode = union(enum) { edit, input: Input, question: Question };

const Job = union(enum) {
    find: struct { finder: core.search.Finder, interactive: bool },
    replace: core.search.Replacer,
};

pub const Editor = struct {
    gpa: Allocator,
    env: Env,
    tabs: std.ArrayListUnmanaged(*Tab) = .empty,
    active: usize = 0,
    mode: Mode = .edit,
    message: std.ArrayListUnmanaged(u8) = .empty,
    message_bad: bool = false,
    clip: std.ArrayListUnmanaged(u8) = .empty,
    /// Bytes for the terminal, sent after the next frame.
    out: std.ArrayListUnmanaged(u8) = .empty,
    size: tui.Size = .{ .width = 80, .height = 24 },
    rows: std.ArrayListUnmanaged(Row) = .empty,
    /// The line being drawn, with its colours.
    scratch: syntax.Scratch = .{},
    now: u64 = 0,
    last_disk_check: u64 = 0,
    quit: bool = false,
    /// Everything on screen must be sent again.
    redraw: bool = false,

    // Searching.
    query: std.ArrayListUnmanaged(u8) = .empty,
    template: std.ArrayListUnmanaged(u8) = .empty,
    use_regex: bool = false,
    ignore_case: bool = false,
    regex: ?*Regex = null,
    regex_arena: std.heap.ArenaAllocator,
    job: ?Job = null,
    replaced: usize = 0,

    // Mouse and paste.
    dragging: bool = false,
    click_at: u64 = 0,
    click_off: ?u64 = null,
    pasting: bool = false,
    paste_cr: bool = false,
    /// Saving was asked for on the way out of a text.
    after_save: enum { stay, close, quit } = .stay,
    save_target: ?[]const u8 = null,
    save_overwrite: bool = false,
    save_protected_ok: bool = false,
    save_no_copy: bool = false,
    found: ?Journal.Found = null,

    pub fn init(gpa: Allocator, env: Env) Editor {
        return .{ .gpa = gpa, .env = env, .regex_arena = .init(gpa) };
    }

    pub fn deinit(e: *Editor) void {
        e.endJob();
        e.dropFound();
        while (e.tabs.items.len > 0) e.removeTab(e.tabs.items.len - 1);
        e.tabs.deinit(e.gpa);
        e.setMode(.edit);
        e.message.deinit(e.gpa);
        e.clip.deinit(e.gpa);
        e.out.deinit(e.gpa);
        e.rows.deinit(e.gpa);
        e.query.deinit(e.gpa);
        e.template.deinit(e.gpa);
        e.dropRegex();
        e.regex_arena.deinit();
        if (e.save_target) |p| e.gpa.free(p);
        e.* = undefined;
    }

    pub fn tab(e: *Editor) *Tab {
        return e.tabs.items[e.active];
    }

    fn random(e: *Editor) u64 {
        e.env.seed = e.env.seed *% 0x5851F42D4C957F2D +% 0x14057B7EF767814F;
        return e.env.seed ^ e.env.seed >> 32;
    }

    pub fn say(e: *Editor, bad: bool, comptime fmt: []const u8, args: anytype) void {
        e.message.clearRetainingCapacity();
        e.message.print(e.gpa, fmt, args) catch {};
        e.message_bad = bad;
    }

    fn setMode(e: *Editor, m: Mode) void {
        if (e.mode == .input) e.mode.input.text.deinit(e.gpa);
        e.mode = m;
    }

    fn ask(e: *Editor, what: Ask, initial: []const u8) !void {
        var in: Input = .{ .ask = what };
        try in.text.appendSlice(e.gpa, initial[0..@min(initial.len, max_input)]);
        in.at = in.text.items.len;
        e.setMode(.{ .input = in });
        e.message.clearRetainingCapacity();
    }

    // ---- texts ----

    fn addTab(e: *Editor, path: ?[]const u8, title: []const u8, key: [32]u8) !*Tab {
        const t = try e.gpa.create(Tab);
        errdefer e.gpa.destroy(t);
        var doc = try Document.init(e.gpa, e.random());
        errdefer doc.deinit();
        const own_title = try view.printable(e.gpa, title);
        errdefer e.gpa.free(own_title);
        const own_path = if (path) |p| try e.gpa.dupe(u8, p) else null;
        errdefer if (own_path) |p| e.gpa.free(p);
        var j = try Journal.init(e.gpa, e.env.fs, e.env.state_dir, path orelse "", key);
        errdefer j.deinit();
        try e.tabs.append(e.gpa, t);
        t.* = .{ .doc = doc, .path = own_path, .title = own_title, .journal = j };
        t.doc.observer = t.observer();
        e.active = e.tabs.items.len - 1;
        e.setMode(.edit);
        return t;
    }

    fn removeTab(e: *Editor, i: usize) void {
        const t = e.tabs.orderedRemove(i);
        if (t.loader) |l| e.env.fs.close(l.h) catch {};
        t.doc.deinit();
        t.journal.deinit();
        t.colours.deinit(e.gpa);
        e.gpa.free(t.title);
        if (t.path) |p| e.gpa.free(p);
        e.gpa.destroy(t);
        if (e.active > i or (e.active == e.tabs.items.len and e.active > 0)) e.active -= 1;
    }

    pub fn newText(e: *Editor) !void {
        _ = try e.addTab(null, "untitled", Journal.untitledKey(e.random()));
    }

    /// Offer a text that never had a name, left by a crash.
    pub fn recoverUntitled(e: *Editor, key: [32]u8) !bool {
        const t = try e.addTab(null, "untitled", key);
        const found = t.journal.recover(null, 0, e.random()) catch null;
        e.found = found orelse {
            e.removeTab(e.active);
            return false;
        };
        e.setMode(.{ .question = .recover });
        return true;
    }

    fn absolute(e: *Editor, a: Allocator, name: []const u8) ![]u8 {
        return if (name.len > 0 and name[0] == '/') a.dupe(u8, name) else std.fmt.allocPrint(a, "{s}{s}{s}", .{
            e.env.cwd, if (std.mem.endsWith(u8, e.env.cwd, "/")) "" else "/", name,
        });
    }

    /// The key of a file's journal is made from the file's own name, links followed, so that
    /// two names for one file share it.
    fn journalKey(e: *Editor, path: []const u8) [32]u8 {
        var buf: [fs_mod.max_path]u8 = undefined;
        return Journal.keyFor(fs_mod.resolve(e.env.fs, path, &buf) catch path);
    }

    /// Open a file, or a new text that will be one. `line` from 1, 0 for the start.
    pub fn openFile(e: *Editor, name: []const u8) !void {
        const path = try e.absolute(e.gpa, name);
        defer e.gpa.free(path);
        for (e.tabs.items, 0..) |t, i| {
            if (t.path != null and std.mem.eql(u8, t.path.?, path)) {
                e.active = i;
                return;
            }
        }
        const f = e.env.fs;
        const st: ?fs_mod.Stat = f.stat(path) catch |err| switch (err) {
            error.NotFound => null,
            else => return e.cannot("open", name, fs_mod.describe(err)),
        };
        if (st) |s| if (s.kind != .file) return e.cannot("open", name, if (s.kind == .dir) "it is a directory" else "it is not an ordinary file");
        if (st == null) {
            const dir: ?fs_mod.Stat = f.stat(fs_mod.dirName(path)) catch null;
            if (dir == null or dir.?.kind != .dir) return e.cannot("open", name, "its directory does not exist");
        }
        const h: ?fs_mod.Handle = if (st != null) f.open(path, .read, 0) catch |err| {
            return e.cannot("open", name, fs_mod.describe(err));
        } else null;
        errdefer if (h) |x| f.close(x) catch {};
        // The empty text a start without arguments makes is not worth keeping.
        const blank: ?usize = if (e.tabs.items.len == 1 and e.tabs.items[0].path == null and
            e.tabs.items[0].doc.len() == 0 and !e.tabs.items[0].doc.modified()) 0 else null;
        const t = try e.addTab(path, fs_mod.baseName(path), e.journalKey(path));
        if (blank) |b| e.removeTab(b);
        if (h) |x| {
            // What was looked at must be what is read.
            const s = f.statHandle(x) catch st.?;
            t.loader = .{ .h = x, .hash = .init(0), .before = s };
            t.identity = s.identity();
            // Colours from the first screen on; studied again when all of it is there.
            t.colours.setLanguage(syntax.detect(path, ""));
            try e.load(t, slice_bytes);
        } else {
            e.say(false, "New file", .{});
            t.study();
            e.lookForRecovery(t);
        }
    }

    fn cannot(e: *Editor, what: []const u8, name: []const u8, why: []const u8) !void {
        const shown = try view.printable(e.gpa, name);
        defer e.gpa.free(shown);
        e.say(true, "Cannot {s} {s}: {s}", .{ what, shown, why });
        if (e.tabs.items.len == 0) {
            try e.newText();
        }
    }

    /// Read on for about `budget` bytes.
    fn load(e: *Editor, t: *Tab, budget: usize) !void {
        const l = &t.loader.?;
        var did: usize = 0;
        while (did < budget) {
            const part = try e.gpa.alloc(u8, load_chunk);
            var n: usize = 0;
            const failed: ?fs_mod.Error = while (n < part.len) {
                const k = e.env.fs.read(l.h, l.off + n, part[n..]) catch |err| break err;
                if (k == 0) break null;
                n += k;
            } else null;
            // A file growing faster than it is read would never end.
            const endless = l.off > l.before.size +| (64 << 20);
            if (failed != null or endless) {
                e.gpa.free(part);
                t.read_only = true;
                e.say(true, "Only part of the file could be read ({s}); it cannot be edited", .{if (failed) |x| fs_mod.describe(x) else "it does not end"});
                return e.loaded(t);
            }
            if (n == 0) {
                e.gpa.free(part);
                return e.loaded(t);
            }
            const fit = if (n < part.len) e.gpa.realloc(part, n) catch |err| {
                e.gpa.free(part);
                return err;
            } else part;
            l.hash.update(fit);
            t.doc.appendLoaded(fit) catch |err| {
                e.gpa.free(fit);
                t.read_only = true;
                e.loaded(t);
                return err;
            };
            l.off += n;
            did += n;
        }
    }

    fn loaded(e: *Editor, t: *Tab) void {
        var l = t.loader.?;
        const after = e.env.fs.statHandle(l.h) catch l.before;
        e.env.fs.close(l.h) catch {};
        t.loader = null;
        t.doc.detectNewline();
        t.study();
        t.journal.setBase(.{ .size = t.doc.len(), .hash = l.hash.final() });
        if (!after.identity().eql(l.before.identity()) and !t.read_only) {
            e.say(true, "The file changed while it was being read; F5 reads it again", .{});
            t.disk_changed = true;
        }
        if (!t.read_only) e.lookForRecovery(t);
    }

    fn lookForRecovery(e: *Editor, t: *Tab) void {
        const j = &t.journal;
        const found = j.recover(if (t.identity != null) &t.doc else null, j.base.hash, e.random()) catch |err| {
            e.say(true, "Could not look for unsaved text: {s}", .{switch (err) {
                error.OutOfMemory, error.TooLarge => "out of memory",
                else => |x| fs_mod.describe(x),
            }});
            return;
        };
        if (found) |f| {
            if (f.how == .lost_base) {
                var buf: [fs_mod.max_path]u8 = undefined;
                e.say(true, "Unsaved edits belong to an older version of this file; kept in {s}", .{j.lostPath(&buf)});
                return;
            }
            e.dropFound();
            e.found = f;
            for (e.tabs.items, 0..) |x, i| {
                if (x == t) e.active = i;
            }
            e.setMode(.{ .question = .recover });
        } else if (j.in_use) {
            e.say(true, "This file is open in another zedit; saving there and here will conflict", .{});
        }
    }

    fn dropFound(e: *Editor) void {
        if (e.found) |*f| f.deinit();
        e.found = null;
    }

    fn answerRecover(e: *Editor, use: bool) !void {
        const t = e.tab();
        if (use) {
            t.doc.deinit();
            t.doc = e.found.?.doc.?;
            e.found = null;
            t.doc.observer = t.observer();
            t.sel = .{};
            t.study();
            t.journal.keepFound(&t.doc);
            t.recorded_revision = t.doc.revision;
            e.say(false, "Recovered. Ctrl+S writes it to the file; closing without saving discards it", .{});
        } else {
            t.journal.discardFound();
            e.dropFound();
            e.say(false, "The unsaved text was discarded", .{});
        }
    }

    // ---- time ----

    /// There is work that should not wait for an event.
    pub fn busy(e: *const Editor) bool {
        if (e.job != null) return true;
        for (e.tabs.items) |t| if (t.loader != null) return true;
        if (e.tabs.items.len == 0) return false;
        const t = e.tabs.items[e.active];
        return t.colours.behind(&t.doc.text, t.top);
    }

    /// Milliseconds until `tick` has something to do.
    pub fn nextTick(e: *const Editor) u32 {
        var due: u64 = e.last_disk_check + disk_check_ms;
        for (e.tabs.items) |t| if (t.first_unrecorded) |f| {
            due = @min(due, t.last_edit + record_idle_ms, f + record_latest_ms);
        };
        return @intCast(@min(due -| e.now, disk_check_ms));
    }

    /// Do a slice of whatever is going on.
    pub fn work(e: *Editor) !void {
        for (e.tabs.items) |t| if (t.loader != null) {
            try e.load(t, slice_bytes);
            return;
        };
        if (e.job != null) return e.runJob();
        const t = e.tab();
        if (t.colours.behind(&t.doc.text, t.top)) try t.colours.advance(e.gpa, &t.doc.text, 1 << 14);
    }

    pub fn tick(e: *Editor, now: u64) void {
        e.now = now;
        for (e.tabs.items) |t| {
            if (t.journal.dirty() and t.loader == null and !t.doc.modified()) {
                // Undone back to what the file holds: nothing to protect.
                t.journal.clear();
                t.first_unrecorded = null;
            }
            if (t.doc.revision != t.recorded_revision and t.journal.dirty()) {
                t.last_edit = now;
                t.recorded_revision = t.doc.revision;
                if (t.first_unrecorded == null) t.first_unrecorded = now;
            }
            if (t.first_unrecorded) |f| {
                if (now >= t.last_edit + record_idle_ms or now >= f + record_latest_ms) e.record(t);
            }
        }
        if (now >= e.last_disk_check + disk_check_ms) e.checkDisk();
    }

    fn record(e: *Editor, t: *Tab) void {
        t.first_unrecorded = null;
        const before = t.journal.failure;
        t.journal.flush(&t.doc);
        if (t.journal.failure) |f| {
            t.first_unrecorded = e.now;
            t.last_edit = e.now;
            if (before == null) e.say(true, "Unsaved text is not protected against a crash: {s}", .{fs_mod.describe(f)});
        }
    }

    /// The program is about to be stopped: leave everything recoverable.
    pub fn recordAll(e: *Editor) void {
        for (e.tabs.items) |t| t.journal.flush(&t.doc);
    }

    pub fn checkDisk(e: *Editor) void {
        e.last_disk_check = e.now;
        if (e.tabs.items.len == 0) return;
        const t = e.tab();
        if (t.loader != null or t.path == null or t.disk_changed) return;
        const want = t.identity orelse return;
        const s = e.env.fs.stat(t.path.?) catch |err| {
            if (err == error.NotFound) {
                t.disk_changed = true;
                e.say(true, "The file is gone from the disk; saving writes it again", .{});
            }
            return;
        };
        if (!s.identity().eql(want)) {
            t.disk_changed = true;
            e.say(true, "Changed on disk by another program. F5 loads it (Ctrl+Z goes back)", .{});
        }
    }

    /// Take the file as it is on disk now, as an edit that can be undone.
    fn reload(e: *Editor) !void {
        const t = e.tab();
        const path = t.path orelse return e.say(true, "This text has no file yet", .{});
        const f = e.env.fs;
        const h = f.open(path, .read, 0) catch |err| return e.say(true, "Cannot read the file: {s}", .{fs_mod.describe(err)});
        defer f.close(h) catch {};
        const s = f.statHandle(h) catch |err| return e.say(true, "Cannot read the file: {s}", .{fs_mod.describe(err)});
        if (s.kind != .file) return e.say(true, "It is not an ordinary file any more", .{});
        const bytes = f.readAll(e.gpa, h, 1 << 32) catch |err| return e.say(true, "Cannot read the file: {t}", .{err});
        defer e.gpa.free(bytes);
        const line = t.line();
        t.doc.closeGroup();
        const at: Selection = .at(0);
        _ = try t.doc.replace(0, t.doc.len(), bytes, .other, t.sel, at);
        t.doc.closeGroup();
        t.doc.markSaved();
        t.doc.detectNewline();
        t.identity = s.identity();
        t.disk_changed = false;
        t.journal.clear();
        t.journal.setBase(.{ .size = bytes.len, .hash = core.save.Hash.hash(0, bytes) });
        t.sel = .at(t.doc.text.lineStart(@min(line, t.doc.text.newlines())).?);
        t.scrolled = false;
        e.say(false, "Loaded from disk", .{});
    }

    // ---- saving ----

    fn startSave(e: *Editor) !void {
        const t = e.tab();
        if (t.loader != null) return e.say(true, "Still loading", .{});
        if (t.read_only) return e.say(true, "This text cannot be saved", .{});
        e.save_overwrite = false;
        e.save_protected_ok = false;
        e.save_no_copy = false;
        if (e.save_target) |p| e.gpa.free(p);
        e.save_target = null;
        if (t.path == null) return e.ask(.save_as, "");
        try e.doSave();
    }

    fn saveAs(e: *Editor, name: []const u8) !void {
        if (e.save_target) |p| e.gpa.free(p);
        e.save_target = null;
        e.save_target = try e.absolute(e.gpa, name);
        const t = e.tab();
        if (t.path != null and std.mem.eql(u8, t.path.?, e.save_target.?)) {
            e.gpa.free(e.save_target.?);
            e.save_target = null;
        }
        try e.doSave();
    }

    fn doSave(e: *Editor) !void {
        const t = e.tab();
        const f = e.env.fs;
        const path = e.save_target orelse t.path.?;
        const elsewhere = e.save_target != null;
        const st: ?fs_mod.Stat = f.stat(path) catch null;
        if (st) |s| {
            if (elsewhere and !e.save_overwrite) return e.setMode(.{ .question = .overwrite_existing });
            if (s.kind == .file and s.mode & 0o222 == 0 and !e.save_protected_ok) return e.setMode(.{ .question = .write_protected });
        }
        const r = save_mod.save(f, .{
            .path = path,
            .text = &t.doc.text,
            .expect = if (elsewhere) null else t.identity,
            .overwrite = e.save_overwrite,
            .without_backup = e.save_no_copy,
            .new_mode = e.env.new_mode,
            .nonce = e.random(),
            .backup = t.journal.backup(),
            .ctx = &t.journal,
            .beforeCommit = noteSaving,
        }) catch |err| {
            switch (err) {
                error.ChangedOnDisk => return e.setMode(.{ .question = .overwrite_changed }),
                error.NoSafeWay => return e.setMode(.{ .question = .no_copy }),
                error.NotRegular => e.say(true, "NOT SAVED: that is not an ordinary file", .{}),
                error.Damaged => e.say(true, "NOT SAVED: the file is damaged; a whole copy is kept for recovery. Save again", .{}),
                else => |x| e.say(true, "NOT SAVED: {s}", .{fs_mod.describe(x)}),
            }
            e.after_save = .stay;
            return;
        };
        t.journal.clear();
        if (elsewhere) {
            const title = try view.printable(e.gpa, fs_mod.baseName(path));
            e.gpa.free(t.title);
            t.title = title;
            const key = e.journalKey(path);
            const j = try Journal.init(e.gpa, f, e.env.state_dir, path, key);
            t.journal.deinit();
            t.journal = j;
            if (t.path) |p| e.gpa.free(p);
            t.path = e.save_target;
            e.save_target = null;
            t.study();
        }
        t.identity = r.identity;
        t.disk_changed = false;
        t.doc.markSaved();
        t.journal.setBase(.{ .size = t.doc.len(), .hash = r.hash });
        t.first_unrecorded = null;
        e.say(!r.dir_synced, "Saved {d} lines{s}{s}", .{
            t.doc.text.lineCount() - @intFromBool(t.doc.len() == t.doc.text.lineStart(t.doc.text.newlines()).?),
            if (r.how == .in_place) ", in place" else "",
            if (r.dir_synced) "" else "; the directory could not be synced, so a power cut now may undo it",
        });
        const then = e.after_save;
        e.after_save = .stay;
        switch (then) {
            .stay => {},
            .close => try e.closeNow(),
            .quit => {
                try e.closeNow();
                try e.startQuit();
            },
        }
    }

    fn noteSaving(ctx: *anyopaque, hash: u64, size: u64) void {
        const j: *Journal = @ptrCast(@alignCast(ctx)); // zig-lens-ignore: NAKED-POINTER-CAST the save's own context
        j.noteSaving(hash, size);
    }

    fn startClose(e: *Editor) !void {
        const t = e.tab();
        if (t.doc.modified() and !t.read_only) return e.setMode(.{ .question = .close });
        try e.closeNow();
    }

    /// Close the text for good; its unsaved changes are not wanted.
    fn closeNow(e: *Editor) !void {
        const t = e.tab();
        if (t.loader == null) t.journal.clear();
        e.removeTab(e.active);
        if (e.tabs.items.len == 0 and !e.quit) e.quit = true;
    }

    fn startQuit(e: *Editor) !void {
        for (e.tabs.items, 0..) |t, i| {
            if (t.doc.modified() and !t.read_only) {
                e.active = i;
                return e.setMode(.{ .question = .quit });
            }
        }
        for (e.tabs.items) |t| if (t.loader == null) t.journal.clear();
        e.quit = true;
    }

    fn answer(e: *Editor, q: Question, yes: bool) !void {
        e.setMode(.edit);
        switch (q) {
            .recover => try e.answerRecover(yes),
            .close, .quit => if (yes) {
                e.after_save = if (q == .close) .close else .quit;
                try e.startSave();
            } else {
                try e.closeNow();
                if (q == .quit) {
                    e.quit = false;
                    try e.startQuit();
                }
            },
            .overwrite_changed, .overwrite_existing => if (yes) {
                e.save_overwrite = true;
                try e.doSave();
            } else e.notSaved(),
            .write_protected => if (yes) {
                e.save_protected_ok = true;
                try e.doSave();
            } else e.notSaved(),
            .no_copy => if (yes) {
                e.save_no_copy = true;
                try e.doSave();
            } else e.notSaved(),
            .replace_this => try e.replaceOne(yes),
        }
    }

    fn notSaved(e: *Editor) void {
        e.after_save = .stay;
        e.say(false, "Not saved", .{});
    }

    // ---- searching ----

    fn dropRegex(e: *Editor) void {
        if (e.regex) |r| {
            r.deinit();
            e.gpa.destroy(r);
        }
        e.regex = null;
    }

    fn endJob(e: *Editor) void {
        if (e.job) |*j| switch (j.*) {
            .find => |*f| f.finder.deinit(),
            .replace => |*r| r.deinit(),
        };
        e.job = null;
    }

    /// Compile the query; says what is wrong with it and returns false when it cannot.
    fn compile(e: *Editor) !bool {
        e.endJob();
        e.dropRegex();
        const r = try e.gpa.create(Regex);
        r.* = Regex.compile(e.gpa, e.query.items, .{ .literal = !e.use_regex, .ignore_case = e.ignore_case }) catch |err| {
            e.gpa.destroy(r);
            if (err == error.OutOfMemory) return error.OutOfMemory;
            e.say(true, "Bad search: {s}", .{core.regex.describe(err)});
            return false;
        };
        e.regex = r;
        return true;
    }

    fn startFind(e: *Editor, direction: core.search.Direction, interactive: bool) !void {
        if (e.query.items.len == 0) return e.ask(.find, "");
        if (e.regex == null and !try e.compile()) return;
        const t = e.tab();
        const text = &t.doc.text;
        const from = switch (direction) {
            // Not the match the cursor is on, unless replacing starts here.
            .forward => if (interactive or t.sel.isEmpty()) t.sel.to() else @max(t.sel.to(), text.nextBoundary(t.sel.from())),
            .backward => t.sel.from(),
        };
        e.endJob();
        // Made first: a failure must not leave `job` half written.
        const finder: core.search.Finder = try .init(e.gpa, e.regex.?, text, from, direction);
        e.job = .{ .find = .{ .finder = finder, .interactive = interactive } };
        try e.runJob();
    }

    fn runJob(e: *Editor) !void {
        const t = e.tab();
        switch (e.job.?) {
            .find => |*f| switch (f.finder.run(&t.doc.text, slice_bytes)) {
                .paused => e.say(false, "Searching... Esc stops", .{}),
                .none => {
                    const interactive = f.interactive;
                    e.endJob();
                    if (interactive) e.saidReplaced() else e.say(true, "Not found", .{});
                },
                .found => |m| {
                    const interactive = f.interactive;
                    const wrapped = f.finder.wrapped;
                    e.endJob();
                    if (interactive and wrapped) return e.saidReplaced();
                    e.select(.{ .anchor = m.start, .head = m.end });
                    if (interactive) return e.setMode(.{ .question = .replace_this });
                    e.say(false, "{s}{s}", .{ if (wrapped) "Went round the end of the text" else "", if (m.start == m.end) " (empty match)" else "" });
                },
            },
            .replace => |*r| {
                const p = r.run(&t.doc, slice_bytes, t.sel) catch |err| {
                    e.endJob();
                    switch (err) {
                        error.TooComplex => return e.say(true, "Nothing replaced: a match is too long to work out its groups", .{}),
                        error.OutOfMemory => return error.OutOfMemory,
                        error.TooLarge => return error.TooLarge,
                    }
                };
                switch (p) {
                    .working => e.say(false, "Replacing... Esc stops", .{}),
                    .done => |n| {
                        e.endJob();
                        e.replaced += n;
                        e.clampSelection();
                        e.saidReplaced();
                    },
                }
            },
        }
    }

    fn saidReplaced(e: *Editor) void {
        e.say(e.replaced == 0, "{d} replaced", .{e.replaced});
    }

    fn cancelJob(e: *Editor) void {
        if (e.job.? == .replace) e.job.?.replace.cancel(&e.tab().doc);
        e.endJob();
        e.say(false, "Stopped", .{});
    }

    fn parseTemplate(e: *Editor) !?core.regex.Template {
        _ = e.regex_arena.reset(.retain_capacity);
        return core.regex.Template.parse(e.regex_arena.allocator(), e.template.items, !e.use_regex, e.regex.?.groups) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TrailingBackslash => {
                e.say(true, "Bad replacement: backslash at the end", .{});
                return null;
            },
            error.NoSuchGroup => {
                e.say(true, "Bad replacement: there is no such group", .{});
                return null;
            },
            error.UnknownEscape => {
                e.say(true, "Bad replacement: unknown escape", .{});
                return null;
            },
        };
    }

    fn replaceOne(e: *Editor, yes: bool) !void {
        const t = e.tab();
        const m: core.regex.Match = .{ .start = t.sel.from(), .end = t.sel.to() };
        const tpl = try e.parseTemplate() orelse return;
        if (yes) {
            const caps = core.regex.captures(e.gpa, e.regex.?, &t.doc.text, m) catch |err| {
                if (err == error.TooComplex) return e.say(true, "The match is too long to work out its groups", .{});
                return error.OutOfMemory;
            };
            var ins: std.ArrayListUnmanaged(u8) = .empty;
            defer ins.deinit(e.gpa);
            try tpl.write(e.gpa, &ins, &t.doc.text, m, &caps, t.doc.newline.bytes());
            t.doc.closeGroup();
            _ = try t.doc.replace(m.start, m.end - m.start, ins.items, .other, t.sel, .at(m.start + ins.items.len));
            t.doc.closeGroup();
            t.sel = .at(m.start + ins.items.len);
            e.replaced += 1;
        } else t.sel = .at(m.end);
        // An empty match would be found again where it is.
        if (m.start == m.end) {
            if (t.sel.head == t.doc.len()) return e.saidReplaced();
            t.sel = .at(t.doc.right(t.sel.head));
        }
        try e.startFind(.forward, true);
    }

    fn replaceRest(e: *Editor) !void {
        const tpl = try e.parseTemplate() orelse return;
        e.setMode(.edit);
        e.endJob();
        const replacer: core.search.Replacer = try .init(e.gpa, e.regex.?, tpl);
        e.job = .{ .replace = replacer };
        try e.runJob();
    }

    // ---- editing ----

    fn clampSelection(e: *Editor) void {
        const t = e.tab();
        const n = t.doc.len();
        t.sel.head = @min(t.sel.head, n);
        t.sel.anchor = @min(t.sel.anchor, n);
        t.scrolled = false;
    }

    fn select(e: *Editor, s: Selection) void {
        const t = e.tab();
        t.sel = s;
        t.goal = null;
        t.scrolled = false;
        t.doc.closeGroup();
    }

    fn editable(e: *Editor) bool {
        const t = e.tab();
        if (t.loader != null) {
            e.say(true, "Still loading", .{});
            return false;
        }
        if (t.read_only) {
            e.say(true, "This text cannot be edited", .{});
            return false;
        }
        return true;
    }

    /// Replace the selection by `s`.
    pub fn insert(e: *Editor, s: []const u8, kind: core.document.Kind) !void {
        if (!e.editable()) return;
        const t = e.tab();
        const from = t.sel.from();
        const n = t.sel.to() - from;
        if (n > 0) t.doc.closeGroup();
        const after: Selection = .at(from + s.len);
        _ = try t.doc.replace(from, n, s, kind, t.sel, after);
        t.sel = after;
        t.goal = null;
        t.marking = false;
        t.scrolled = false;
    }

    fn erase(e: *Editor, from: u64, to: u64, kind: core.document.Kind) !void {
        if (from == to or !e.editable()) return;
        const t = e.tab();
        _ = try t.doc.replace(from, to - from, "", kind, t.sel, .at(from));
        t.sel = .at(from);
        t.goal = null;
        t.marking = false;
        t.scrolled = false;
    }

    fn eraseTo(e: *Editor, comptime where: fn (*const Document, u64) u64, kind: core.document.Kind) !void {
        const t = e.tab();
        if (!t.sel.isEmpty()) {
            t.doc.closeGroup();
            return e.erase(t.sel.from(), t.sel.to(), .other);
        }
        const other = where(&t.doc, t.sel.head);
        try e.erase(@min(other, t.sel.head), @max(other, t.sel.head), kind);
    }

    fn enter(e: *Editor) !void {
        if (!e.editable()) return;
        const t = e.tab();
        // The new line starts with the blanks of this one.
        var buf: [258]u8 = undefined;
        const nl = t.doc.newline.bytes();
        @memcpy(buf[0..nl.len], nl);
        const from = t.sel.from();
        const start = t.doc.text.startOfLine(from);
        const got = t.doc.text.copy(start, buf[nl.len..][0..@intCast(@min(from - start, 256))]);
        var n: usize = 0;
        while (n < got and (buf[nl.len + n] == ' ' or buf[nl.len + n] == '\t')) n += 1;
        t.doc.closeGroup();
        try e.insert(buf[0 .. nl.len + n], .other);
        // One level more after an opening bracket, where that means something.
        if (from > start and switch (t.colours.lang) {
            .zig, .c, .json, .toml, .shell => true,
            .plain, .markdown => false,
        }) {
            const last = t.doc.text.byteAt(from - 1).?;
            if (last == '{' or last == '[' or last == '(') {
                var unit: [16]u8 = undefined;
                const u = e.indentUnit(&unit, 0);
                const after: Selection = .at(t.sel.head + u.len);
                try t.doc.replaceMore(t.sel.head, 0, u, after);
                t.sel = after;
            }
        }
        t.doc.closeGroup();
    }

    /// What one press of Tab puts in at column `col`.
    fn indentUnit(e: *Editor, buf: *[16]u8, col: u64) []const u8 {
        const t = e.tab();
        if (t.indent.tabs) return "\t";
        const w = t.indent.width;
        const n = w - @as(usize, @intCast(col % w));
        @memset(buf[0..n], ' ');
        return buf[0..n];
    }

    /// The lines the selection touches; a line it only reaches the start of is left out.
    fn selectedLines(t: *const Tab) [2]u64 {
        const first = t.doc.text.lineOf(t.sel.from());
        var last = t.doc.text.lineOf(t.sel.to());
        if (last > first and t.doc.text.lineStart(last).? == t.sel.to()) last -= 1;
        return .{ first, last };
    }

    fn tabKey(e: *Editor) !void {
        const t = e.tab();
        const text = &t.doc.text;
        const lines = selectedLines(t);
        if (text.lineOf(t.sel.from()) != text.lineOf(t.sel.to())) return e.shiftLines(lines, true);
        const from = t.sel.from();
        const col = view.columnOf(text, text.startOfLine(from), from, e.env.tab_width) orelse 0;
        var unit: [16]u8 = undefined;
        try e.insert(e.indentUnit(&unit, col), .typing);
    }

    /// Indent or outdent whole lines, as one undo step, the selection staying on them.
    fn shiftLines(e: *Editor, lines: [2]u64, in: bool) !void {
        if (!e.editable()) return;
        const t = e.tab();
        const text = &t.doc.text;
        var unit: [16]u8 = undefined;
        const u = e.indentUnit(&unit, 0);
        const before = t.sel;
        var sel = t.sel;
        t.doc.closeGroup();
        var begun = false;
        errdefer if (begun) {
            _ = t.doc.undo() catch {};
        };
        var l = lines[1] + 1;
        while (l > lines[0]) {
            l -= 1;
            const start = text.lineStart(l).?;
            const end = text.contentEnd(l);
            if (in and start == end) continue;
            var del: u64 = 0;
            if (!in) {
                var lead: [16]u8 = undefined;
                const s = lead[0..text.copy(start, lead[0..@intCast(@min(lead.len, end - start))])];
                const most: usize = if (t.indent.tabs) e.env.tab_width else t.indent.width;
                while (del < s.len and del < most and s[@intCast(del)] == ' ') del += 1;
                if (del == 0 and s.len > 0 and s[0] == '\t') del = 1;
                if (del == 0) continue;
            }
            const ins = if (in) u else "";
            for ([_]*u64{ &sel.anchor, &sel.head }) |p| {
                if (p.* > start or (in and p.* == start and !before.isEmpty() and p.* != before.from())) p.* = @max(start, p.* + ins.len -| del);
            }
            if (begun) {
                try t.doc.replaceMore(start, del, ins, sel);
            } else begun = try t.doc.replace(start, del, ins, .other, before, sel);
        }
        t.doc.closeGroup();
        t.sel = sel;
        t.goal = null;
        t.scrolled = false;
    }

    /// `}` typed on a line of blanks goes one level back first.
    fn closeBracket(e: *Editor, c: u21) !bool {
        const t = e.tab();
        if ((c != '}' and c != ']' and c != ')') or !t.sel.isEmpty() or t.read_only or t.loader != null) return false;
        if (t.colours.lang == .plain or t.colours.lang == .markdown) return false;
        const at = t.sel.head;
        const start = t.doc.text.startOfLine(at);
        var lead: [256]u8 = undefined;
        if (at == start or at - start > lead.len) return false;
        const s = lead[0..t.doc.text.copy(start, lead[0..@intCast(at - start)])];
        for (s) |b| if (b != ' ' and b != '\t') return false;
        var del: usize = 0;
        if (s[s.len - 1] == '\t') del = 1 else while (del < t.indent.width and del < s.len and s[s.len - 1 - del] == ' ') del += 1;
        // Only back from where the line above left off: a line already brought back stays.
        const line_no = t.doc.text.lineOf(at);
        if (line_no == 0) return false;
        const above = t.doc.text.lineStart(line_no - 1).?;
        var other: [256]u8 = undefined;
        const o = other[0..t.doc.text.copy(above, &other)];
        var n: usize = 0;
        while (n < o.len and (o[n] == ' ' or o[n] == '\t')) n += 1;
        const above_end = t.doc.text.contentEnd(line_no - 1);
        const opens = above_end > above and std.mem.indexOfScalar(u8, "{[(", t.doc.text.byteAt(above_end - 1).?) != null;
        if (s.len < n + @intFromBool(opens)) return false;
        var b: [4]u8 = undefined;
        t.doc.closeGroup();
        const to = at - del + 1;
        _ = try t.doc.replace(at - del, del, core.utf8.encode(c, &b), .other, t.sel, .at(to));
        t.doc.closeGroup();
        t.sel = .at(to);
        t.goal = null;
        t.scrolled = false;
        return true;
    }

    fn undoRedo(e: *Editor, redo: bool) !void {
        if (!e.editable()) return;
        const t = e.tab();
        const s = if (redo) try t.doc.redo() else try t.doc.undo();
        if (s) |x| {
            t.sel = x;
            e.clampSelection();
            t.goal = null;
            t.marking = false;
        } else e.say(false, "Nothing to {s}", .{if (redo) "redo" else "undo"});
    }

    // ---- clipboard ----

    fn copySelection(e: *Editor) !bool {
        const t = e.tab();
        if (t.sel.isEmpty()) {
            e.say(false, "Nothing is selected", .{});
            return false;
        }
        const n = std.math.cast(usize, t.sel.to() - t.sel.from()) orelse return error.OutOfMemory;
        try e.clip.resize(e.gpa, n);
        _ = t.doc.text.copy(t.sel.from(), e.clip.items);
        try e.sendClip();
        t.marking = false;
        return true;
    }

    /// Give the clipboard to the terminal (OSC 52).
    fn sendClip(e: *Editor) !void {
        const s = e.clip.items;
        if (s.len > max_osc52) {
            return e.say(false, "Copied, but too long for the terminal's clipboard: only here", .{});
        }
        const enc = std.base64.standard.Encoder;
        try e.out.appendSlice(e.gpa, "\x1b]52;c;");
        _ = enc.encode(try e.out.addManyAsSlice(e.gpa, enc.calcSize(s.len)), s);
        try e.out.appendSlice(e.gpa, "\x1b\\");
        e.say(false, "Copied {d} bytes", .{s.len});
    }

    fn cutLine(e: *Editor) !void {
        if (!e.editable()) return;
        const t = e.tab();
        const line = t.line();
        const from = t.doc.text.lineStart(line).?;
        const to = t.doc.text.lineStart(line + 1) orelse t.doc.len();
        if (from == to) return;
        t.sel = .{ .anchor = from, .head = to };
        _ = try e.copySelection();
        t.doc.closeGroup();
        try e.erase(from, to, .other);
    }

    /// Text from outside, with whatever line endings it came with, gets the file's own.
    /// A paste arrives in pieces; `paste_cr` remembers a CR at the end of the last.
    fn paste(e: *Editor, bytes: []const u8) !void {
        if (e.mode == .input) return e.typeInput(bytes);
        if (e.mode != .edit or !e.editable()) return;
        const nl = e.tab().doc.newline.bytes();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(e.gpa);
        if (!e.pasting) e.paste_cr = false;
        for (bytes) |b| {
            if (b == '\n' and e.paste_cr) {
                e.paste_cr = false;
                continue;
            }
            e.paste_cr = b == '\r';
            if (b == '\r' or b == '\n') try out.appendSlice(e.gpa, nl) else try out.append(e.gpa, b);
        }
        if (!e.pasting) e.tab().doc.closeGroup();
        e.pasting = true;
        try e.insert(out.items, .paste);
    }

    // ---- moving ----

    fn move(e: *Editor, to: u64, extend: bool) void {
        const t = e.tab();
        t.sel.head = to;
        if (!extend and !t.marking) t.sel.anchor = to;
        t.goal = null;
        t.scrolled = false;
        t.doc.closeGroup();
    }

    fn moveLines(e: *Editor, delta: i64, extend: bool) void {
        const t = e.tab();
        const text = &t.doc.text;
        const line = t.line();
        const last = text.newlines();
        const want: u64 = if (delta < 0) line -| @abs(delta) else @min(line +| @abs(delta), last);
        if (want == line) {
            return e.move(if (delta < 0) text.lineStart(line).? else text.contentEnd(line), extend);
        }
        const goal = t.goal orelse view.columnOf(text, text.lineStart(line).?, t.sel.head, e.env.tab_width) orelse view.max_scan;
        const p = view.seek(text, text.lineStart(want).?, 0, text.contentEnd(want), goal, e.env.tab_width);
        e.move(p.off, extend);
        t.goal = goal;
    }

    fn home(e: *Editor, extend: bool) void {
        const t = e.tab();
        const start = t.doc.text.startOfLine(t.sel.head);
        var r = t.doc.text.reader(start);
        for (0..view.max_scan) |_| {
            const u = r.peek() orelse break;
            if (!u.is(' ') and !u.is('\t')) break;
            r.off += 1;
        }
        // To the first character that is not blank; from there to the very start.
        e.move(if (t.sel.head == r.off) start else r.off, extend);
    }

    fn sideways(e: *Editor, comptime where: fn (*const Document, u64) u64, right: bool, extend: bool) void {
        const t = e.tab();
        if (!extend and !t.marking and !t.sel.isEmpty()) {
            return e.move(if (right) t.sel.to() else t.sel.from(), false);
        }
        e.move(where(&t.doc, t.sel.head), extend);
    }

    fn goTo(e: *Editor, s: []const u8) !void {
        const t = e.tab();
        const text = &t.doc.text;
        var parts = std.mem.splitScalar(u8, std.mem.trim(u8, s, " "), ':');
        const line = std.fmt.parseInt(u64, parts.first(), 10) catch return e.say(true, "Not a line number", .{});
        const col = if (parts.next()) |c| std.fmt.parseInt(u64, c, 10) catch return e.say(true, "Not a column number", .{}) else 1;
        const l = @min(line -| 1, text.newlines());
        e.move(view.seek(text, text.lineStart(l).?, 0, text.contentEnd(l), col -| 1, e.env.tab_width).off, false);
    }

    /// `+LINE[:COL]` from the command line.
    pub fn goToArg(e: *Editor, s: []const u8) !void {
        while (e.tab().loader != null) try e.load(e.tab(), slice_bytes);
        try e.goTo(s);
    }

    fn pageRows(e: *const Editor) u16 {
        return @max(e.textRows(), 2) - 1;
    }

    fn scroll(e: *Editor, delta: i64) void {
        const t = e.tab();
        const last = t.doc.text.newlines();
        t.top = if (delta < 0) t.top -| @abs(delta) else @min(t.top + @abs(delta), last);
        t.scrolled = true;
    }

    fn switchTab(e: *Editor, forward: bool) void {
        const n = e.tabs.items.len;
        e.active = if (forward) (e.active + 1) % n else (e.active + n - 1) % n;
        e.message.clearRetainingCapacity();
        e.last_disk_check = 0;
    }

    fn openHelp(e: *Editor) !void {
        for (e.tabs.items, 0..) |t, i| {
            if (t.read_only and t.path == null) {
                e.active = i;
                return;
            }
        }
        const t = try e.addTab(null, "help", Journal.untitledKey(e.random()));
        t.doc.observer = null;
        t.journal.dir = null;
        try t.doc.appendCopy(help_text);
        t.read_only = true;
    }

    // ---- events ----

    pub fn handle(e: *Editor, ev: tui.Event, now: u64) !void {
        e.now = now;
        if (ev != .paste) e.pasting = false;
        switch (ev) {
            .resize => |r| {
                e.size = .{ .width = r.width, .height = r.height };
                e.tab().scrolled = false;
            },
            .paste => |s| if (e.job == null) try e.paste(s),
            .focus => |f| if (f == .gained) e.checkDisk(),
            .mouse => |m| if (e.job == null) try e.mouse(m),
            .key => |k| {
                if (e.job != null) {
                    if (ev.isEscape() or ev.isCtrlC()) e.cancelJob();
                    return;
                }
                switch (e.mode) {
                    .edit => {
                        e.message.clearRetainingCapacity();
                        try e.editKey(k);
                    },
                    .input => try e.inputKey(k),
                    .question => |q| try e.questionKey(q, k),
                }
            },
            else => {},
        }
    }

    fn questionKey(e: *Editor, q: Question, k: tui.KeyEvent) !void {
        const c: u21 = switch (k.key) {
            .char => |c| if (k.modifiers.ctrl) (if (c == 'c') @as(u21, 27) else return) else c,
            .special => |s| if (s == .escape) 27 else return,
        };
        switch (c) {
            'y', 'Y' => try e.answer(q, true),
            'n', 'N' => try e.answer(q, false),
            'a', 'A' => if (q == .replace_this) {
                // From here to the end and round to where it began: all that is left.
                try e.replaceRest();
            },
            27 => {
                e.setMode(.edit);
                switch (q) {
                    .recover => {
                        e.tab().journal.leaveFound();
                        e.dropFound();
                        e.say(false, "The unsaved text is kept and will be offered again", .{});
                    },
                    .replace_this => e.saidReplaced(),
                    .close, .quit => {},
                    else => e.notSaved(),
                }
            },
            else => {},
        }
    }

    fn typeInput(e: *Editor, s: []const u8) !void {
        const in = &e.mode.input;
        for (s) |b| {
            // A prompt is one line.
            if (b == '\n' or b == '\r' or b == 0 or in.text.items.len >= max_input) continue;
            try in.text.insert(e.gpa, in.at, b);
            in.at += 1;
        }
    }

    fn inputKey(e: *Editor, k: tui.KeyEvent) !void {
        const in = &e.mode.input;
        const s = in.text.items;
        const searching = in.ask == .find or in.ask == .replace_find;
        switch (k.key) {
            .char => |c| if (k.modifiers.ctrl) switch (c) {
                'c' => e.cancelInput(),
                'h' => e.inputErase(),
                'a' => in.at = 0,
                'e' => in.at = s.len,
                'u' => {
                    in.text.replaceRangeAssumeCapacity(0, in.at, ""); // zig-lens-ignore: ASSUME-CAPACITY only removes
                    in.at = 0;
                },
                'v' => try e.typeInput(e.clip.items),
                else => {},
            } else if (k.modifiers.alt) {
                if (searching and c == 'r') e.use_regex = !e.use_regex;
                if (searching and c == 'c') e.ignore_case = !e.ignore_case;
            } else {
                var b: [4]u8 = undefined;
                try e.typeInput(core.utf8.encode(c, &b));
            },
            .special => |sp| switch (sp) {
                .escape => e.cancelInput(),
                .enter => try e.accept(),
                .backspace => e.inputErase(),
                .delete => if (in.at < s.len) {
                    const n = core.utf8.decode(s[in.at..]).len;
                    in.text.replaceRangeAssumeCapacity(in.at, n, ""); // zig-lens-ignore: ASSUME-CAPACITY only removes
                },
                .left => if (in.at > 0) {
                    in.at -= core.utf8.decodeLast(s[0..in.at]).len;
                },
                .right => if (in.at < s.len) {
                    in.at += core.utf8.decode(s[in.at..]).len;
                },
                .home => in.at = 0,
                .end => in.at = s.len,
                else => {},
            },
        }
    }

    fn inputErase(e: *Editor) void {
        const in = &e.mode.input;
        if (in.at == 0) return;
        const n = core.utf8.decodeLast(in.text.items[0..in.at]).len;
        in.at -= n;
        in.text.replaceRangeAssumeCapacity(in.at, n, ""); // zig-lens-ignore: ASSUME-CAPACITY only removes
    }

    fn cancelInput(e: *Editor) void {
        const saving = e.mode.input.ask == .save_as;
        e.setMode(.edit);
        if (saving) e.notSaved();
    }

    fn accept(e: *Editor) !void {
        const what = e.mode.input.ask;
        const s = try e.gpa.dupe(u8, e.mode.input.text.items);
        defer e.gpa.free(s);
        e.setMode(.edit);
        if (s.len == 0 and what != .replace_with) return;
        switch (what) {
            .open => try e.openFile(s),
            .save_as => try e.saveAs(s),
            .go_to => try e.goTo(s),
            .find, .replace_find => {
                e.query.clearRetainingCapacity();
                try e.query.appendSlice(e.gpa, s);
                if (!try e.compile()) {
                    const why = try e.gpa.dupe(u8, e.message.items);
                    defer e.gpa.free(why);
                    // Back to the prompt, with the reason.
                    try e.ask(what, s);
                    e.say(true, "{s}", .{why});
                    return;
                }
                if (what == .find) return e.startFind(.forward, false);
                try e.ask(.replace_with, e.template.items);
            },
            .replace_with => {
                if (!e.editable()) return;
                e.template.clearRetainingCapacity();
                try e.template.appendSlice(e.gpa, s);
                if (try e.parseTemplate() == null) return;
                e.replaced = 0;
                e.tab().sel = .at(e.tab().sel.from());
                try e.startFind(.forward, true);
            },
        }
    }

    /// The selection, when it can seed a search.
    fn searchSeed(e: *Editor, buf: *[256]u8) []const u8 {
        const t = e.tab();
        const n = t.sel.to() - t.sel.from();
        if (n > 0 and n <= buf.len and !e.use_regex) {
            const s = buf[0..t.doc.text.copy(t.sel.from(), buf[0..@intCast(n)])];
            if (std.mem.indexOfAny(u8, s, "\r\n") == null and std.unicode.utf8ValidateSlice(s)) return s;
        }
        return e.query.items;
    }

    fn editKey(e: *Editor, k: tui.KeyEvent) !void {
        const m = k.modifiers;
        const t = e.tab();
        const page: i64 = e.pageRows();
        var seed: [256]u8 = undefined;
        switch (k.key) {
            .char => |c| if (m.ctrl) switch (std.ascii.toLower(@truncate(c))) {
                'q' => try e.startQuit(),
                's' => try e.startSave(),
                'o' => try e.ask(.open, ""),
                'n' => try e.newText(),
                'w' => try e.startClose(),
                'f' => try e.ask(.find, e.searchSeed(&seed)),
                'r' => if (e.editable()) try e.ask(.replace_find, e.searchSeed(&seed)),
                'g' => try e.ask(.go_to, ""),
                'z' => try e.undoRedo(false),
                'y' => try e.undoRedo(true),
                'c' => _ = try e.copySelection(),
                'x' => if (e.editable() and try e.copySelection()) {
                    t.doc.closeGroup();
                    try e.erase(t.sel.from(), t.sel.to(), .other);
                },
                'v' => {
                    t.doc.closeGroup();
                    try e.pasteOwn();
                    t.doc.closeGroup();
                },
                'a' => {
                    t.sel = .{ .anchor = 0, .head = t.doc.len() };
                    t.scrolled = true;
                },
                'k' => try e.cutLine(),
                'l' => e.redraw = true,
                // What Backspace sends on some terminals and serial lines.
                'h' => try e.eraseTo(Document.left, .erasing),
                else => {},
            } else if (m.alt) switch (std.ascii.toLower(@truncate(c))) {
                's' => {
                    if (t.loader == null and !t.read_only) {
                        e.save_overwrite = false;
                        e.save_protected_ok = false;
                        e.save_no_copy = false;
                        try e.ask(.save_as, t.path orelse "");
                    } else e.say(true, "This text cannot be saved", .{});
                },
                'n' => try e.startFind(.forward, false),
                'p' => try e.startFind(.backward, false),
                'a' => {
                    t.marking = !t.marking;
                    if (t.marking) t.sel.anchor = t.sel.head;
                    e.say(false, "{s}", .{if (t.marking) "Selecting: move, then copy or cut" else ""});
                },
                'l' => e.env.line_numbers = !e.env.line_numbers,
                'm' => {
                    e.env.mouse = !e.env.mouse;
                    try e.out.appendSlice(e.gpa, if (e.env.mouse) "\x1b[?1000h\x1b[?1002h\x1b[?1006h" else "\x1b[?1006l\x1b[?1002l\x1b[?1000l");
                    e.say(false, "Mouse {s}", .{if (e.env.mouse) "on" else "off: the terminal selects text itself"});
                },
                'h' => try e.openHelp(),
                ',' => e.switchTab(false),
                '.' => e.switchTab(true),
                else => {},
            } else {
                var b: [4]u8 = undefined;
                if (!try e.closeBracket(c)) try e.insert(core.utf8.encode(c, &b), .typing);
            },
            .special => |s| switch (s) {
                .enter => try e.enter(),
                .tab => if (m.shift) try e.shiftLines(selectedLines(t), false) else try e.tabKey(),
                .backtab => try e.shiftLines(selectedLines(t), false),
                .backspace => if (m.alt or m.ctrl) try e.eraseTo(Document.wordLeft, .other) else try e.eraseTo(Document.left, .erasing),
                .delete => if (m.alt or m.ctrl) try e.eraseTo(Document.wordRight, .other) else try e.eraseTo(Document.right, .erasing),
                .left => if (m.ctrl or m.alt) e.sideways(Document.wordLeft, false, m.shift) else e.sideways(Document.left, false, m.shift),
                .right => if (m.ctrl or m.alt) e.sideways(Document.wordRight, true, m.shift) else e.sideways(Document.right, true, m.shift),
                .up => if (m.ctrl) e.scroll(-1) else e.moveLines(-1, m.shift),
                .down => if (m.ctrl) e.scroll(1) else e.moveLines(1, m.shift),
                .page_up => if (m.ctrl) e.switchTab(false) else e.moveLines(-page, m.shift),
                .page_down => if (m.ctrl) e.switchTab(true) else e.moveLines(page, m.shift),
                .home => if (m.ctrl) e.move(0, m.shift) else e.home(m.shift),
                .end => e.move(if (m.ctrl) t.doc.len() else t.doc.text.endOfLine(t.sel.head), m.shift),
                .escape => {
                    t.marking = false;
                    t.sel.anchor = t.sel.head;
                },
                .f1 => try e.openHelp(),
                .f3 => try e.startFind(if (m.shift) .backward else .forward, false),
                .f5 => if (e.editable()) try e.reload(),
                else => {},
            },
        }
    }

    /// Paste what was copied here, its line endings made the file's own.
    fn pasteOwn(e: *Editor) !void {
        if (e.clip.items.len == 0) return e.say(false, "Nothing was copied here; the terminal's own paste works too", .{});
        const crlf = std.mem.indexOf(u8, e.clip.items, "\r\n") != null;
        if (crlf == (e.tab().doc.newline == .crlf) or std.mem.indexOfScalar(u8, e.clip.items, '\n') == null) {
            return e.insert(e.clip.items, .other);
        }
        const from: []const u8 = if (crlf) "\r\n" else "\n";
        const out = try e.gpa.alloc(u8, std.mem.replacementSize(u8, e.clip.items, from, e.tab().doc.newline.bytes()));
        defer e.gpa.free(out);
        _ = std.mem.replace(u8, e.clip.items, from, e.tab().doc.newline.bytes(), out);
        try e.insert(out, .other);
    }

    fn mouse(e: *Editor, m: tui.MouseEvent) !void {
        switch (m.kind) {
            .scroll_up => return e.scroll(-3),
            .scroll_down => return e.scroll(3),
            .release => {
                e.dragging = false;
                return;
            },
            .move => return,
            .press, .drag => {},
        }
        if (e.mode != .edit or m.button != .left) return;
        if (m.kind == .press and m.y == 0 and e.barRows() == 1) {
            var x: usize = 0;
            for (e.tabs.items, 0..) |t, i| {
                x += tui.stringWidth(t.title) + 3;
                if (m.x < x) {
                    e.active = i;
                    return;
                }
            }
            return;
        }
        if (m.kind == .drag and !e.dragging) return;
        const top = e.barRows();
        const t = e.tab();
        if (m.kind == .drag) {
            // Dragging past an edge scrolls.
            if (m.y < top + 1 and t.top > 0) e.moveLines(-1, true);
            if (m.y >= top + e.textRows()) e.moveLines(1, true);
        }
        if (e.rows.items.len == 0) return;
        const y = @min(m.y -| top, e.rows.items.len - 1);
        const row = e.rows.items[y];
        const gutter = e.gutterWidth();
        const p = view.seek(&t.doc.text, row.off, row.col, row.end, row.col + (m.x -| gutter), e.env.tab_width);
        if (m.kind == .drag) {
            e.move(p.off, true);
            t.scrolled = true;
            return;
        }
        e.dragging = true;
        const again = e.click_off == p.off and e.now -| e.click_at <= double_click_ms;
        e.click_at = e.now;
        e.click_off = p.off;
        if (again and !m.modifiers.shift) {
            e.select(t.doc.wordAround(p.off));
        } else e.move(p.off, m.modifiers.shift);
        t.scrolled = true;
    }

    // ---- drawing ----

    fn barRows(e: *const Editor) u16 {
        return if (e.tabs.items.len > 1 and e.size.height > 3) 1 else 0;
    }

    fn textRows(e: *const Editor) u16 {
        return (e.size.height -| e.barRows()) -| 2;
    }

    fn gutterWidth(e: *Editor) u16 {
        if (!e.env.line_numbers) return 0;
        var n = e.tab().doc.text.lineCount();
        var digits: u16 = 1;
        while (n >= 10) : (n /= 10) digits += 1;
        const w = @max(digits, 3) + 1;
        return if (w + 10 > e.size.width) 0 else w;
    }

    const styles = struct {
        const bar: Style = .{ .attrs = .{ .reverse = true } };
        const active: Style = .{ .attrs = .{ .bold = true } };
        const number: Style = .{ .fg = Color.bright_black };
        const special: Style = .{ .fg = Color.red };
        const bad: Style = .{ .fg = Color.white, .bg = Color.red };

        /// The terminal's own sixteen colours, so its theme applies.
        fn of(c: syntax.Class) Style {
            return switch (c) {
                .text => .{},
                .keyword => .{ .fg = Color.magenta },
                .type => .{ .fg = Color.cyan },
                .constant, .number => .{ .fg = Color.yellow },
                .string => .{ .fg = Color.green },
                .escape => .{ .fg = Color.bright_green },
                .comment => .{ .fg = Color.bright_black },
                .special => .{ .fg = Color.blue },
                .heading => .{ .fg = Color.cyan, .attrs = .{ .bold = true } },
            };
        }
    };

    /// Scroll so that the cursor shows, unless the view was moved on purpose.
    fn follow(e: *Editor, rows: u16, cols: u16) void {
        const t = e.tab();
        const text = &t.doc.text;
        t.top = @min(t.top, text.newlines());
        if (t.scrolled) return;
        const line = t.line();
        if (line < t.top or line >= t.top + rows) {
            // Far away: put the line in the middle. Near: scroll just enough.
            const near = if (line < t.top) t.top - line <= rows else line - t.top < 2 * @as(u64, rows);
            t.top = if (!near) line -| rows / 2 else if (line < t.top) line else line - rows + 1;
        }
        if (view.columnOf(text, text.lineStart(line).?, t.sel.head, e.env.tab_width)) |col| {
            const margin: u64 = @min(8, cols / 4);
            if (col < t.left or (t.left > 0 and col < t.left + margin)) t.left = col -| margin * 2;
            if (col < cols -| 1) t.left = 0;
            if (col + 1 > t.left + cols) t.left = col + 1 + margin - cols;
        } else t.left = 0;
    }

    pub fn draw(e: *Editor, b: *tui.Buffer) !?tui.Position {
        e.size = b.size();
        b.clear();
        if (e.size.width < 4 or e.size.height < 3) return null;
        const t = e.tab();
        const text = &t.doc.text;
        const top = e.barRows();
        const rows = e.textRows();
        const gut = e.gutterWidth();
        const cols = e.size.width - gut;
        e.follow(@max(rows, 1), cols);
        if (top == 1) e.drawTabs(b);

        var cursor: ?tui.Position = null;
        const cursor_line = t.line();
        e.rows.clearRetainingCapacity();
        const scratch = &e.scratch;
        var state = try t.colours.stateAt(e.gpa, text, t.top);
        for (0..rows) |i| {
            const y: u16 = top + @as(u16, @intCast(i));
            const line = t.top + i;
            const start = text.lineStart(line) orelse break;
            const end = text.contentEnd(line);
            if (gut > 0) {
                var nb: [24]u8 = undefined;
                const s = std.fmt.bufPrint(&nb, "{d}", .{line + 1}) catch "";
                _ = b.writeStr(gut - 1 - @as(u16, @intCast(@min(s.len, gut - 1))), y, s, if (line == cursor_line) .{} else styles.number);
            }
            var at: view.Place = .{ .off = start, .col = 0 };
            if (line == cursor_line and t.sel.head - start > view.max_scan) {
                if (t.far_left < start or !view.within(text, t.far_left, t.sel.head, cols - 1, e.env.tab_width)) {
                    t.far_left = view.backFrom(text, start, t.sel.head, cols / 2, e.env.tab_width);
                }
                at.off = t.far_left;
                at.col = at.off - start;
            } else if (t.left > 0) {
                at = view.seek(text, start, 0, end, t.left, e.env.tab_width);
                if (at.off - start >= view.max_scan) at.off = end;
            }
            try e.rows.append(e.gpa, .{ .line = line, .off = at.off, .col = @max(at.col, 0), .end = end });
            state = scratch.line(t.colours.lang, state, text, line);
            const cx = e.drawRow(b, y, gut, at, if (at.off - start > view.max_scan) at.col else t.left, start, end);
            if (line == cursor_line) if (cx) |x| {
                cursor = .{ .x = x, .y = y };
            };
        }
        e.drawStatus(b, e.size.height - 2);
        if (e.drawBottom(b, e.size.height - 1)) |p| cursor = p;
        return cursor;
    }

    /// Draw one line from `at`; `left` is the column at the text area's left edge. Returns
    /// where the cursor is, if on this row and in view.
    fn drawRow(e: *Editor, b: *tui.Buffer, y: u16, gut: u16, at: view.Place, left: u64, start: u64, end: u64) ?u16 {
        const t = e.tab();
        const from = t.sel.from();
        const to = t.sel.to();
        var r = t.doc.text.reader(at.off);
        var col = at.col;
        const right = left + (b.width - gut);
        var cursor: ?u16 = null;
        while (col < right) {
            if (r.off == t.sel.head and col >= left) cursor = gut + @as(u16, @intCast(col - left));
            if (r.off >= end) break;
            const c = view.next(&r, col, e.env.tab_width) orelse break;
            const selected = c.start >= from and c.start < to;
            var x = col;
            for (c.cells[0..c.n]) |cell| {
                const w: u64 = if (cell.wide) 2 else 1;
                const i = c.start - start;
                var style: Style = if (cell.special) styles.special else if (i < e.scratch.len) styles.of(e.scratch.classes[@intCast(i)]) else .{};
                if (selected) style = style.reverse();
                if (x >= left and x + w <= right) {
                    b.set(gut + @as(u16, @intCast(x - left)), y, .{
                        .char = cell.cp,
                        .style = style,
                        .wide = if (cell.wide) .wide else .narrow,
                        .marks = cell.marks,
                    });
                } else if (cell.wide and x + 1 >= left and x < right) {
                    // Half in view: a mark in its place.
                    b.set(gut + @as(u16, @intCast(@max(x, left) - left)), y, .{ .char = if (x < left) '<' else '>', .style = styles.special });
                }
                x += w;
            }
            col += c.cols;
        }
        // The line's end, when it is selected or not like the others.
        if (r.off >= end and col >= left and col < right) {
            const x = gut + @as(u16, @intCast(col - left));
            const next_line = end < t.doc.len();
            const crlf = next_line and t.doc.text.byteAt(end) == '\r';
            const odd = next_line and crlf != (t.doc.newline == .crlf);
            const selected = next_line and end >= from and end < to;
            if (odd) {
                const mark: []const u8 = if (crlf) "^M" else "$";
                _ = b.writeStr(x, y, mark, if (selected) styles.number.reverse() else styles.number);
            } else if (selected) b.set(x, y, .{ .char = ' ', .style = .{ .attrs = .{ .reverse = true } } });
        }
        return cursor;
    }

    fn drawTabs(e: *Editor, b: *tui.Buffer) void {
        b.fill(.{ .x = 0, .y = 0, .width = b.width, .height = 1 }, .{ .char = ' ', .style = styles.bar });
        var x: u16 = 0;
        for (e.tabs.items, 0..) |t, i| {
            const st = if (i == e.active) styles.active else styles.bar;
            x += b.writeStr(x, 0, if (t.doc.modified()) " *" else "  ", st);
            x += b.writeStr(x, 0, t.title, st);
            x += b.writeStr(x, 0, " ", st);
            if (x >= b.width) break;
        }
    }

    fn drawStatus(e: *Editor, b: *tui.Buffer, y: u16) void {
        const t = e.tab();
        const text = &t.doc.text;
        b.fill(.{ .x = 0, .y = y, .width = b.width, .height = 1 }, .{ .char = ' ', .style = styles.bar });
        var lb: [512]u8 = undefined;
        var rb: [160]u8 = undefined;
        const line = t.line();
        const start = text.lineStart(line).?;
        const col = view.columnOf(text, start, t.sel.head, e.env.tab_width);
        var cb: [64]u8 = undefined;
        const lang = t.colours.lang.name();
        const right = std.fmt.bufPrint(&rb, " {s} {s}{s}{s}{d}:{d}{s}/{d} ", .{
            e.underCursor(&cb),
            lang,
            if (lang.len > 0) " " else "",
            if (t.doc.newline == .crlf) "CRLF " else "",
            line + 1,
            (col orelse t.sel.head - start) + 1,
            if (col == null) "b" else "",
            text.lineCount(),
        }) catch "";
        const left = std.fmt.bufPrint(&lb, " {s}{s}{s}{s}", .{
            t.title[0..@min(t.title.len, 200)],
            if (t.doc.modified()) " [changed]" else "",
            if (t.read_only) " [read only]" else "",
            if (t.loader != null) " [loading]" else if (t.disk_changed) " [differs on disk]" else "",
        }) catch "";
        const rw: u16 = @intCast(@min(tui.stringWidth(right), b.width));
        _ = b.writeTruncated(0, y, b.width - rw, left, styles.bar);
        _ = b.writeStr(b.width - rw, y, right, styles.bar);
    }

    /// The code points under the cursor when they are not plainly visible.
    fn underCursor(e: *Editor, buf: *[64]u8) []const u8 {
        const t = e.tab();
        var r = t.doc.text.reader(t.sel.head);
        const end = r.nextCluster();
        r.off = t.sel.head;
        var w = std.Io.Writer.fixed(buf);
        var n: usize = 0;
        while (r.off < end and n < 4) : (n += 1) {
            const u = r.next() orelse break;
            if (n == 0 and u.valid and u.cp < 0x7F and (u.cp >= 0x20 or u.cp == '\n' or u.cp == '\t' or u.cp == '\r') and r.off == end) return "";
            if (n == 0 and u.is('\r')) return "";
            (if (u.valid) w.print("U+{X:0>4} ", .{u.cp}) else w.print("byte {X:0>2} ", .{u.cp})) catch break;
        }
        if (r.off < end) w.writeAll("+ ") catch {};
        return w.buffered();
    }

    fn drawBottom(e: *Editor, b: *tui.Buffer, y: u16) ?tui.Position {
        switch (e.mode) {
            .edit => {
                const s = if (e.message.items.len > 0) e.message.items else "^S save  ^F find  ^R replace  ^G line  ^Z undo  ^Q quit  F1 help";
                const st: Style = if (e.message.items.len == 0) styles.number else if (e.message_bad) styles.bad else .{};
                _ = b.writeTruncated(0, y, b.width, s, st);
                return null;
            },
            .question => |q| {
                const s: []const u8 = switch (q) {
                    .close, .quit => "Save the changes first? y yes, n no (they are lost), Esc go back",
                    .overwrite_changed => "Changed on disk by another program. Write over it? y/n",
                    .overwrite_existing => "That file exists. Write over it? y/n",
                    .write_protected => "The file is marked read-only. Write it anyway? y/n",
                    .no_copy => "No safety copy could be made; a crash could damage the file. Write it? y/n",
                    .recover => "Unsaved text from a crash. Use it? y yes, n delete it, Esc later",
                    .replace_this => "Replace this one? y yes, n no, a all, Esc stop",
                };
                const n = b.writeTruncated(0, y, b.width, s, .{ .attrs = .{ .bold = true } });
                return .{ .x = @min(n, b.width - 1), .y = y };
            },
            .input => |*in| {
                var lb: [96]u8 = undefined;
                const label = std.fmt.bufPrint(&lb, "{s}{s}{s}: ", .{
                    switch (in.ask) {
                        .open => "Open",
                        .save_as => "Save as",
                        .find => "Find",
                        .replace_find => "Replace",
                        .replace_with => "Replace with",
                        .go_to => "Go to line[:column]",
                    },
                    if (in.ask != .find and in.ask != .replace_find) "" else if (e.use_regex) " (regex, Alt+R)" else " (text, Alt+R)",
                    if (in.ask != .find and in.ask != .replace_find) "" else if (e.ignore_case) " (any case, Alt+C)" else "",
                }) catch "";
                var x = b.writeTruncated(0, y, b.width, label, .{ .attrs = .{ .bold = true } });
                if (e.message.items.len > 0 and e.message_bad) {
                    const mw: u16 = @intCast(@min(tui.stringWidth(e.message.items), b.width / 2));
                    _ = b.writeTruncated(b.width - mw, y, mw, e.message.items, styles.bad);
                }
                // Show the end of what is before the cursor.
                const s = in.text.items;
                var from: usize = 0;
                const room = b.width -| x -| 1;
                while (from < in.at and inputWidth(s[from..in.at]) > room) from += core.utf8.decode(s[from..]).len;
                x = drawInput(b, x, y, s[from..in.at]);
                const cur = x;
                _ = drawInput(b, x, y, s[in.at..]);
                return .{ .x = @min(cur, b.width - 1), .y = y };
            },
        }
    }

    fn inputWidth(s: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const u = core.utf8.decode(s[i..]);
            n += inputCell(u).w;
            i += u.len;
        }
        return n;
    }

    fn inputCell(u: core.utf8.Unit) struct { cell: tui.Cell, w: u16 } {
        const w = if (u.valid) tui.charWidth(u.cp) else 0;
        // A prompt shows every character on its own; what has no width gets a stand-in.
        if (w == 0 or tui.core.width.isFormat(u.cp)) return .{ .cell = .{ .char = 0xB7, .style = styles.special }, .w = 1 };
        return .{ .cell = .{ .char = u.cp, .wide = if (w == 2) .wide else .narrow }, .w = w };
    }

    fn drawInput(b: *tui.Buffer, x0: u16, y: u16, s: []const u8) u16 {
        var x = x0;
        var i: usize = 0;
        while (i < s.len and x < b.width) {
            const u = core.utf8.decode(s[i..]);
            const c = inputCell(u);
            b.set(x, y, c.cell);
            x +|= c.w;
            i += u.len;
        }
        return x;
    }
};
