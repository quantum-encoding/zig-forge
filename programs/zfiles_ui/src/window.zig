//! The window: where one is, what is there, and what can be done with it. It asks before anything
//! that cannot be taken back, and hands jobs to the program that uses it (`Host`).

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const client = @import("zcomp_client");
const names = @import("names.zig");
const jobs = @import("jobs.zig");
const rows = @import("rows.zig");
const address = @import("address.zig");
const Reader = @import("reader.zig").Reader;
const isText = @import("reader.zig").isText;
const w = zui.widgets;
const sym = zui.event.sym;
const Entry = rows.Entry;

pub const Listing = struct {
    /// Holds the entries and their names.
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    /// There are more than this holds.
    cut: bool = false,

    pub fn add(l: *Listing, e: Entry) error{OutOfMemory}!void {
        const a = l.arena.allocator();
        var x = e;
        x.name = try a.dupe(u8, e.name);
        try l.entries.append(a, x);
    }
};

pub const Host = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        /// Read a folder, in any order, without "." and "..".
        list: *const fn (*anyopaque, path: []const u8, *Listing) jobs.Fault!void,
        /// The first bytes of a file, never waiting for any.
        read: *const fn (*anyopaque, path: []const u8, buf: []u8) jobs.Fault![]const u8,
        /// Begin; then `begun`, `failed` and at last `finished` are called. The job is copied.
        start: *const fn (*anyopaque, jobs.Job) jobs.Fault!void,
        /// Have it stop soon, and tidy up. `finished(true)` is called when it has.
        stop: *const fn (*anyopaque) void,
        /// Open a terminal in this folder.
        terminal: *const fn (*anyopaque, path: []const u8) jobs.Fault!void,
        /// Open the text editor with this file, if it is one that can be changed there.
        edit: *const fn (*anyopaque, path: []const u8) Editing,
        /// Milliseconds, from anywhere.
        now: *const fn (*anyopaque) u64,
    };
};

/// What became of a text file that was to be edited.
pub const Editing = enum {
    opened,
    /// The user may not write to it.
    read_only,
    too_large,
    /// The program is missing, or did not start.
    no_editor,
};

/// A new file is a text file unless its name is given another ending.
const text_ending = ".txt";
const Act = enum { open, terminal, up, home, trash, new_folder, new_file, rename, copy, cut, paste, delete, restore, erase, empty, all, hidden, refresh };

pub const Window = struct {
    ui: zui.Ui = undefined,
    allocator: std.mem.Allocator,
    host: Host,
    home: []const u8,
    trash_files: ?[]const u8,
    path: std.ArrayList(u8) = .empty,
    listing: Listing,
    show_hidden: bool = false,
    list: rows.Rows,
    reader: Reader = .{},
    read_buf: []u8,
    reading: bool = false,

    root: w.Box = .{ .padding = 8, .spacing = 8 },
    bar: w.Box = .{ .dir = .horizontal },
    up: w.Button = .{ .label = "Up" },
    address: address.Address,
    actions: w.Button = .{ .label = "Actions" },
    status: w.Label = .{ .text = "" },
    field: w.TextField = .{},
    /// In place of the address while one is typed.
    address_field: w.TextField = .{ .placeholder = "Path" },
    typing_address: bool = false,
    bar_kids: [3]zui.Widget = undefined,
    kids: [3]zui.Widget = undefined,
    menu: w.Menu = .{ .items = &.{} },
    items: [16]w.MenuItem = undefined,
    acts: [16]Act = undefined,
    /// The folders that the address has no room for, and where in the path each ends.
    folds: w.Menu = .{ .items = &.{} },
    fold_items: [max_folds]w.MenuItem = undefined,
    fold_ends: [max_folds]usize = undefined,
    fold_text: [max_folds][names.max_shown + 3]u8 = undefined,
    dialog: w.Dialog = .{ .title = "", .message = "", .buttons = &.{} },
    asking: enum { none, conflict, erase, told } = .none,
    naming: enum { none, new_folder, new_file, rename } = .none,
    renaming: []const u8 = "",
    /// The folder the menu was opened on, by its row; null: the one that is shown.
    menu_folder: ?usize = null,

    /// Paths copied or cut, for pasting.
    held: std.ArrayList([]u8) = .empty,
    held_cut: bool = false,
    /// Text for other programs to paste, new when `did_copy` is set; the program that uses this sets it
    /// back, as it does `want_paste`: the user pastes here, and what comes goes to `pasted`.
    copied: std.ArrayList(u8) = .empty,
    did_copy: bool = false,
    want_paste: bool = false,
    /// The process's own `App` callback, called with `self`.
    on_copy: ?*const fn (*anyopaque, i32) void = null,
    /// What the job under way, or being asked about, consists of.
    plan: std.heap.ArenaAllocator,
    job: std.ArrayList(jobs.Item) = .empty,
    kind: jobs.Kind = .copy,
    asked: usize = 0,
    busy: bool = false,
    failures: usize = 0,
    first_failure: std.ArrayList(u8) = .empty,
    quit: bool = false,

    title_buf: [names.max_shown]u8 = undefined,
    status_buf: [names.max_shown + 200]u8 = undefined,
    text_buf: [names.max_shown + 1600]u8 = undefined,

    pub const read_limit = 256 << 10;
    const max_folds = 12;

    /// `self` stays where it is afterwards, and so do the paths.
    pub fn init(self: *Window, allocator: std.mem.Allocator, host: Host, home: []const u8, trash_files: ?[]const u8) !void {
        self.* = .{
            .allocator = allocator,
            .host = host,
            .home = home,
            .trash_files = trash_files,
            .listing = .{ .arena = std.heap.ArenaAllocator.init(allocator) },
            .plan = std.heap.ArenaAllocator.init(allocator),
            .list = .{ .ctx = self, .cb = &callbacks },
            .address = .{ .ctx = self, .cb = &address_callbacks, .trash = trash_files },
            .read_buf = try allocator.alloc(u8, read_limit),
        };
        errdefer allocator.free(self.read_buf);
        self.status.ink = .ink2;
        self.up.on_click = .{ .ctx = self, .f = upClicked };
        self.actions.on_click = .{ .ctx = self, .f = actionsClicked };
        self.menu.on_activate = .{ .ctx = self, .f = menuChosen };
        self.dialog.on_result = .{ .ctx = self, .f = answered };
        self.folds.on_activate = .{ .ctx = self, .f = foldChosen };
        self.address_field.on_submit = .{ .ctx = self, .f = addressTyped };
        self.field.on_submit = .{ .ctx = self, .f = named };
        self.bar_kids = .{ self.up.widget(), self.address.widget(), self.actions.widget() };
        self.bar.kids = &self.bar_kids;
        self.bar.constraints = &.{ .{ .fixed = 56 }, .{ .flex = 1 }, .{ .fixed = 84 } };
        self.kids = .{ self.bar.widget(), self.list.widget(), self.status.widget() };
        self.root.kids = &self.kids;
        self.root.constraints = &.{ .{ .fixed = 32 }, .{ .flex = 1 }, .{ .fixed = 28 } };
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.root.widget());
        // These take another's place later, and must know the window to be painted again.
        self.reader.node.ui = &self.ui;
        self.field.node.ui = &self.ui;
        self.address_field.node.ui = &self.ui;
        self.ui.setFocus(self.list.widget());
        self.enter(home, null);
    }

    pub fn deinit(self: *Window) void {
        self.ui.deinit();
        self.listing.arena.deinit();
        self.plan.deinit();
        for (self.held.items) |h| self.allocator.free(h);
        self.held.deinit(self.allocator);
        self.first_failure.deinit(self.allocator);
        self.path.deinit(self.allocator);
        self.copied.deinit(self.allocator);
        self.allocator.free(self.read_buf);
    }

    pub fn options(self: *Window) client.Options {
        return .{ .title = "Files", .name = "files", .width = 720, .height = 480, .min_width = 420, .min_height = 260, .on_key = key, .on_close = closing, .on_copy = self.on_copy, .ctx = self };
    }

    // ---- where -----------------------------------------------------------------------------

    fn inTrash(self: *const Window) bool {
        return if (self.trash_files) |t| std.mem.eql(u8, self.path.items, t) else false;
    }

    /// Whether this is something in the trash, however deep: that is not for changing.
    fn underTrash(self: *const Window) bool {
        return if (self.trash_files) |t| names.within(self.path.items, t) else false;
    }

    /// Show the folder `path`, with the keys at `keep`. If it cannot be read, say why and stay.
    pub fn enter(self: *Window, path: []const u8, keep: ?[]const u8) void {
        // A name being typed is for something in the folder that was shown.
        self.endNaming();
        var l: Listing = .{ .arena = std.heap.ArenaAllocator.init(self.allocator) };
        self.host.vt.list(self.host.ctx, path, &l) catch |e| {
            // A trash nobody has used is empty.
            const unused = e == error.NotThere and self.trash_files != null and std.mem.eql(u8, path, self.trash_files.?);
            if (!unused) {
                l.arena.deinit();
                var b: [200]u8 = undefined;
                return self.tell("This folder cannot be opened", path, jobs.explain(&b, e, ""));
            }
        };
        const same = std.mem.eql(u8, path, self.path.items);
        const top = self.list.top;
        const place = if (same) self.list.cursor else 0;
        // `path` and `keep` may be in what is about to go.
        const a = l.arena.allocator();
        const new = a.dupe(u8, path) catch return l.arena.deinit();
        const at = if (keep) |k| a.dupe(u8, k) catch null else null;
        self.path.clearRetainingCapacity();
        self.path.appendSlice(self.allocator, new) catch return l.arena.deinit();
        // Hidden ones go last, past what is shown; emptying the trash must not leave any unseen.
        const all = self.show_hidden or self.inTrash();
        std.mem.sort(Entry, l.entries.items, all, struct {
            fn less(everything: bool, x: Entry, y: Entry) bool {
                if (!everything and hidden(x) != hidden(y)) return hidden(y);
                return names.before(x.kind == .folder, x.name, y.kind == .folder, y.name);
            }
        }.less);
        var n = l.entries.items.len;
        if (!all) while (n > 0 and hidden(l.entries.items[n - 1])) : (n -= 1) {};
        if (self.reading) self.closeReader();
        self.listing.arena.deinit();
        self.listing = l;
        self.list.set(self.listing.entries.items[0..n], at, place);
        if (same) self.list.top = @min(top, self.list.entries.len);
        if (same) self.list.node.invalidate();
        self.address.set(self.path.items);
        self.up.node.invalidate();
    }

    fn hidden(e: Entry) bool {
        return e.name[0] == '.';
    }

    /// The same folder again, as it is now.
    fn again(self: *Window, keep: ?[]const u8) void {
        const e = self.list.entries;
        self.enter(self.path.items, keep orelse if (e.len > 0) e[self.list.cursor].name else null);
    }

    fn goUp(self: *Window) void {
        if (self.reading) return self.closeReader();
        if (std.mem.eql(u8, self.path.items, "/")) return;
        // Above the trash is only how it is kept.
        if (self.inTrash()) return self.enter(self.home, null);
        self.enter(names.parent(self.path.items), names.base(self.path.items));
    }

    fn opened(ctx: *anyopaque, i: usize) void {
        const self = of(ctx);
        self.endNaming();
        self.endAddress();
        const e = self.list.entries[i];
        const path = names.join(self.listing.arena.allocator(), self.path.items, e.name) catch return;
        if (isFolder(e)) return self.enter(path, null);
        if (e.kind == .other) return self.tell("This cannot be shown", e.name, "It is a device or a pipe, not a file.");
        const got = self.host.vt.read(self.host.ctx, path, self.read_buf) catch |x| {
            var b: [200]u8 = undefined;
            return self.tell("This file cannot be opened", e.name, jobs.explain(&b, x, ""));
        };
        if (!isText(got)) return self.tell("This cannot be shown", e.name, "It is not text.");
        const editing = self.host.vt.edit(self.host.ctx, path);
        if (editing == .opened) return;
        self.reading = true;
        self.relabel();
        self.reader.set(got);
        self.kids[1] = self.reader.widget();
        self.ui.relayout();
        self.ui.setFocus(self.reader.widget());
        self.address.set(path);
        const why = switch (editing) {
            .opened => unreachable, // zig-lens-ignore: UNREACHABLE returned above
            .read_only => "Read only: you may not write to this file.",
            .too_large => "Read only: this file is too large for the text editor.",
            .no_editor => "Read only: the text editor did not open.",
        };
        if (got.len == self.read_buf.len) self.say("{s} Only the first {d} kB are shown.", .{ why, read_limit >> 10 }) else self.say("{s} {d} lines", .{ why, self.reader.lines });
    }

    fn closeReader(self: *Window) void {
        self.reading = false;
        self.relabel();
        self.kids[1] = self.list.widget();
        self.ui.relayout();
        self.ui.setFocus(self.list.widget());
        self.address.set(self.path.items);
        self.count();
    }

    /// What the button at the right is for.
    fn relabel(self: *Window) void {
        self.actions.label = if (self.busy) "Stop" else if (self.reading) "Close" else "Actions";
        self.actions.node.invalidate();
    }

    // ---- the address ----------------------------------------------------------------------

    fn goTo(ctx: *anyopaque, end: usize) void {
        const self = of(ctx);
        const path = self.address.path;
        // The last is where one is already.
        if (end == path.len) return if (!self.reading) self.do(.refresh);
        var rest = address.Parts{ .path = path, .at = end };
        self.enter(path[0..end], if (rest.next()) |p| p.name else null);
        self.keysBack();
    }

    fn unfold(ctx: *anyopaque, folded: usize, x: i32, y: i32) void {
        const self = of(ctx);
        var it = address.Parts{ .path = self.address.path, .trash = self.trash_files };
        // Those nearest to what is shown, if there are more than the menu has.
        for (0..folded -| max_folds) |_| _ = it.next();
        const n = @min(folded, max_folds);
        for (0..n) |i| {
            const p = it.next() orelse return;
            var b: [names.max_shown + 3]u8 = undefined;
            const s = self.short(&b, p.name);
            @memcpy(self.fold_text[i][0..s.len], s);
            self.fold_items[i] = .{ .label = self.fold_text[i][0..s.len] };
            self.fold_ends[i] = p.end;
        }
        self.folds.items = self.fold_items[0..n];
        self.folds.open(&self.ui, x, y);
    }

    fn foldChosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        goTo(ctx.?, of(ctx.?).fold_ends[i]);
    }

    fn typeAddress(ctx: *anyopaque) void {
        const self = of(ctx);
        self.endNaming();
        self.typing_address = true;
        // Spelled out as it is shown, for the field takes no character that does not show.
        const buf = self.allocator.alloc(u8, 5 * address.max) catch return self.endAddress();
        defer self.allocator.free(buf);
        self.address_field.setText(names.safe(buf, self.address.path));
        self.bar_kids[1] = self.address_field.widget();
        self.ui.relayout();
        self.ui.setFocus(self.address_field.widget());
        self.address_field.selectAll(&self.ui);
    }

    fn endAddress(self: *Window) void {
        if (!self.typing_address) return;
        self.typing_address = false;
        self.bar_kids[1] = self.address.widget();
        self.ui.relayout();
        self.ui.setFocus(self.kids[1]);
    }

    fn addressTyped(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self = of(ctx.?);
        const text = self.address_field.text();
        var b: [address.max]u8 = undefined;
        const path = address.resolve(&b, text, self.path.items, self.home) orelse
            return self.tell("Invalid path", text, if (text.len == 0) "No path entered." else "The path is too long or has an invalid \"\\\".");
        self.enter(path, null);
    }

    fn copyAddress(self: *Window) void {
        self.copied.clearRetainingCapacity();
        self.copied.appendSlice(self.allocator, self.address_field.text()) catch return;
        self.did_copy = true;
    }

    /// What the user pasted has come: into the field that has the keys.
    pub fn pasted(self: *Window, text: []const u8) void {
        if (self.ui.n_overlays > 0) return;
        if (self.typing_address) {
            const line = std.mem.trimEnd(u8, text, "\r\n");
            const buf = self.allocator.alloc(u8, 5 * address.max) catch return;
            defer self.allocator.free(buf);
            // The field drops what does not show, and that would be the path of something else.
            self.address_field.insert(&self.ui, if (names.plain(line)) line else names.safe(buf, line));
        } else if (self.naming != .none) self.field.insert(&self.ui, text);
    }

    // ---- words -----------------------------------------------------------------------------

    fn say(self: *Window, comptime fmt: []const u8, args: anytype) void {
        self.status.setText(std.fmt.bufPrint(&self.status_buf, fmt, args) catch return);
    }

    /// What is there and selected.
    fn count(self: *Window) void {
        if (self.busy or self.reading) return;
        const all = self.list.entries.len;
        const n = self.list.count();
        if (self.listing.cut) return self.say("More than {d} items: only these are shown.", .{all});
        if (all == 0) return self.say("Nothing here", .{});
        if (n < 2) return self.say("{d} {s}", .{ all, if (all == 1) "item" else "items" });
        self.say("{d} of {d} items selected", .{ n, all });
    }

    /// Tell the user of something that did not work: about what, and why.
    fn tell(self: *Window, title: []const u8, about: []const u8, why: []const u8) void {
        var b: [names.max_shown + 3]u8 = undefined;
        self.ask(.told, title, std.fmt.bufPrint(&self.text_buf, "{s}\n{s}", .{ self.short(&b, about), why }) catch why, &.{"Close"}, 0);
    }

    /// A name as it fits in a question.
    fn short(self: *Window, b: *[names.max_shown + 3]u8, text: []const u8) []const u8 {
        var s: [names.max_shown]u8 = undefined;
        const got = rows.fit(&self.ui, names.safe(&s, text), 250, b);
        if (got.ptr != b) std.mem.copyForwards(u8, b, got);
        return b[0..got.len];
    }

    fn ask(self: *Window, what: @TypeOf(self.asking), title: []const u8, message: []const u8, buttons: []const []const u8, default: usize) void {
        // One question at a time; a second is of a job that went wrong as the first was asked.
        if (self.ui.isOpen(self.dialog.widget())) return;
        self.dialog.title = title;
        self.dialog.message = message;
        self.dialog.buttons = buttons;
        self.dialog.default = default;
        self.asking = what;
        self.dialog.open(&self.ui);
    }

    // ---- what can be done ------------------------------------------------------------------

    /// `row`: the one it was asked for on, if any.
    fn openMenu(self: *Window, x: i32, y: i32, row: ?usize) void {
        if (self.reading or self.ui.n_overlays > 0) return;
        self.endAddress();
        const n = self.list.count();
        var k: usize = 0;
        const add = struct {
            fn f(s: *Window, i: *usize, act: Act, label: []const u8, on: bool) void {
                s.items[i.*] = .{ .label = label, .enabled = on };
                s.acts[i.*] = act;
                i.* += 1;
            }
        }.f;
        const idle = !self.busy;
        add(self, &k, .open, "Open", n == 1);
        self.menu_folder = null;
        const folder = if (row) |i| n == 1 and isFolder(self.list.entries[i]) else true;
        if (folder and !self.underTrash()) {
            self.menu_folder = row;
            add(self, &k, .terminal, "Open in Terminal", true);
        }
        if (self.inTrash()) {
            add(self, &k, .restore, "Put back", n > 0 and idle);
            add(self, &k, .erase, "Delete for good\u{2026}", n > 0 and idle);
            add(self, &k, .empty, "Empty the trash\u{2026}", self.list.entries.len > 0 and idle);
        } else if (!self.underTrash()) {
            add(self, &k, .copy, "Copy", n > 0);
            add(self, &k, .cut, "Cut", n > 0);
            add(self, &k, .paste, "Paste", self.held.items.len > 0 and idle);
            add(self, &k, .rename, "Rename\u{2026}", n == 1 and idle);
            add(self, &k, .delete, "Move to the trash", n > 0 and idle);
            add(self, &k, .new_folder, "New folder\u{2026}", idle);
            add(self, &k, .new_file, "New file\u{2026}", idle);
        }
        add(self, &k, .all, "Select all", self.list.entries.len > 0);
        add(self, &k, .hidden, if (self.show_hidden) "Hide hidden files" else "Show hidden files", true);
        add(self, &k, .home, "Home", true);
        if (self.trash_files != null) add(self, &k, .trash, "Trash", !self.inTrash());
        self.menu.items = self.items[0..k];
        self.menu.open(&self.ui, x, y);
    }

    fn do(self: *Window, act: Act) void {
        self.endNaming();
        self.endAddress();
        // Two jobs at once could be about the same files.
        const locked = self.busy or self.ui.n_overlays > 0;
        const n = self.list.count();
        switch (act) {
            .open => if (n == 1) opened(self, self.firstSelected().?),
            .terminal => if (!self.underTrash()) self.terminal(null),
            .up => self.goUp(),
            .home => self.enter(self.home, null),
            .trash => if (self.trash_files) |t| self.enter(t, null),
            .refresh => self.again(null),
            .all => self.list.all(),
            .hidden => {
                self.show_hidden = !self.show_hidden;
                self.again(null);
            },
            .copy, .cut => if (n > 0 and !self.underTrash()) self.hold(act == .cut),
            .paste => if (!locked and !self.underTrash()) self.paste(),
            .new_folder => if (!locked and !self.underTrash()) self.name(.new_folder, ""),
            .new_file => if (!locked and !self.underTrash()) self.name(.new_file, text_ending),
            .rename => if (!locked and !self.underTrash() and n == 1) self.name(.rename, self.list.entries[self.firstSelected().?].name),
            .delete => if (!locked and n > 0) {
                if (self.inTrash()) return self.askErase(false);
                if (!self.underTrash()) self.selectedJob(.trash);
            },
            .restore => if (!locked and n > 0 and self.inTrash()) self.selectedJob(.restore),
            .erase => if (!locked and n > 0 and self.inTrash()) self.askErase(false),
            .empty => if (!locked and self.inTrash() and self.list.entries.len > 0) self.askErase(true),
        }
    }

    /// A terminal in the folder of row `on`, or in the one that is shown.
    fn terminal(self: *Window, on: ?usize) void {
        const path = if (on) |i| names.join(self.listing.arena.allocator(), self.path.items, self.list.entries[i].name) catch return else self.path.items;
        self.host.vt.terminal(self.host.ctx, path) catch |e| {
            var b: [200]u8 = undefined;
            self.tell("Terminal did not open", path, if (e == error.NoTools) "The terminal program is missing." else jobs.explain(&b, e, ""));
        };
    }

    fn isFolder(e: Entry) bool {
        return e.kind == .folder or e.enters;
    }

    fn firstSelected(self: *const Window) ?usize {
        for (self.list.entries, 0..) |e, i| if (e.selected) return i;
        return null;
    }

    fn hold(self: *Window, cut: bool) void {
        for (self.held.items) |h| self.allocator.free(h);
        self.held.clearRetainingCapacity();
        for (self.list.entries) |e| if (e.selected) {
            const p = names.join(self.allocator, self.path.items, e.name) catch return;
            self.held.append(self.allocator, p) catch return self.allocator.free(p);
        };
        self.held_cut = cut;
        if (!self.busy) self.say("{d} {s} to paste", .{ self.held.items.len, if (self.held.items.len == 1) "item" else "items" });
    }

    fn fresh(self: *Window, kind: jobs.Kind) std.mem.Allocator {
        _ = self.plan.reset(.retain_capacity);
        self.job = .empty;
        self.kind = kind;
        self.asked = 0;
        return self.plan.allocator();
    }

    fn selectedJob(self: *Window, kind: jobs.Kind) void {
        const a = self.fresh(kind);
        for (self.list.entries) |e| if (e.selected) {
            self.job.append(a, .{ .from = names.join(a, self.path.items, e.name) catch return }) catch return;
        };
        self.start();
    }

    fn askErase(self: *Window, everything: bool) void {
        if (everything) for (self.list.entries) |*e| {
            e.selected = true;
        };
        self.list.node.invalidate();
        const n = self.list.count();
        const i = self.firstSelected() orelse return;
        var b: [names.max_shown + 3]u8 = undefined;
        const message = if (n == 1)
            std.fmt.bufPrint(&self.text_buf, "{s}\nIt cannot be brought back.", .{self.short(&b, self.list.entries[i].name)})
        else
            std.fmt.bufPrint(&self.text_buf, "{d} items, with all that is in them. They cannot be brought back.", .{n});
        self.ask(.erase, if (everything) "Empty the trash?" else "Delete for good?", message catch return, &.{ "Delete for good", "Cancel" }, 1);
    }

    // ---- pasting ---------------------------------------------------------------------------

    fn taken(self: *Window, item_name: []const u8) ?*Entry {
        // The hidden ones too.
        for (self.listing.entries.items) |*e| if (std.mem.eql(u8, e.name, item_name)) return e;
        return null;
    }

    fn paste(self: *Window) void {
        if (self.held.items.len == 0) return;
        const a = self.fresh(if (self.held_cut) .move else .copy);
        for (self.held.items) |h| {
            const from = a.dupe(u8, h) catch return;
            const here = std.mem.eql(u8, names.parent(from), self.path.items);
            if (here and self.held_cut) continue;
            var it: jobs.Item = .{ .from = from, .to = names.join(a, self.path.items, names.base(from)) catch return };
            // A copy beside the original gets another name without a question.
            if (here) it.to = self.free(a, names.base(from)) orelse return;
            self.job.append(a, it) catch return;
        }
        if (self.job.items.len == 0) return self.say("They are here already.", .{});
        self.nextConflict();
    }

    /// A name for `item_name` that nothing here has, nor anything about to come.
    fn free(self: *Window, a: std.mem.Allocator, item_name: []const u8) ?[]const u8 {
        for (2..10_000) |n| {
            var b: [names.max]u8 = undefined;
            const other = names.numbered(&b, item_name, n);
            if (self.taken(other) != null) continue;
            const path = names.join(a, self.path.items, other) catch return null;
            for (self.job.items) |j| {
                if (std.mem.eql(u8, j.to, path)) break;
            } else return path;
        }
        return null;
    }

    /// Ask about the next name that is taken; with none left, begin.
    fn nextConflict(self: *Window) void {
        while (self.asked < self.job.items.len) : (self.asked += 1) {
            const it = &self.job.items[self.asked];
            const there = names.base(it.to);
            const e = self.taken(there) orelse {
                // Two that come from different folders with one name.
                for (self.job.items[0..self.asked]) |other| if (std.mem.eql(u8, other.to, it.to)) {
                    it.to = self.free(self.plan.allocator(), there) orelse return;
                    break;
                };
                continue;
            };
            var b: [names.max_shown + 3]u8 = undefined;
            const s = self.short(&b, there);
            // A folder is not mixed with another, nor put in place of one.
            if (e.kind == .folder) {
                return self.ask(.conflict, "There is a folder of that name", std.fmt.bufPrint(&self.text_buf, "{s}", .{s}) catch return, &.{ "Keep both", "Skip" }, 1);
            }
            return self.ask(.conflict, "There is a file of that name", std.fmt.bufPrint(&self.text_buf, "{s}\nIf it is replaced, the old one goes to the trash.", .{s}) catch return, &.{ "Keep both", "Replace", "Skip" }, 2);
        }
        if (self.job.items.len == 0) return self.count();
        self.start();
    }

    fn conflictAnswered(self: *Window, button: usize) void {
        const it = &self.job.items[self.asked];
        const skip = button + 1 == self.dialog.buttons.len;
        if (skip) {
            _ = self.job.orderedRemove(self.asked);
        } else {
            if (button == 0) it.to = self.free(self.plan.allocator(), names.base(it.to)) orelse return else it.replace = true;
            self.asked += 1;
        }
        self.nextConflict();
    }

    // ---- names -----------------------------------------------------------------------------

    fn name(self: *Window, what: @TypeOf(self.naming), text: []const u8) void {
        self.endAddress();
        self.naming = what;
        self.renaming = self.listing.arena.allocator().dupe(u8, text) catch return;
        self.field.placeholder = switch (what) {
            .rename => "New name",
            .new_file => "Name of the new file",
            else => "Name of the new folder",
        };
        // One that cannot be typed is not put there to be kept by mistake.
        self.field.setText(if (names.wrong(text) == null) text else "");
        // What is typed goes before the ending, which can be changed as well.
        if (what == .new_file) _ = self.field.edit.home();
        self.kids[2] = self.field.widget();
        self.ui.relayout();
        self.ui.setFocus(self.field.widget());
    }

    fn endNaming(self: *Window) void {
        if (self.naming == .none) return;
        self.naming = .none;
        self.kids[2] = self.status.widget();
        self.ui.relayout();
        self.ui.setFocus(self.list.widget());
        self.count();
    }

    fn named(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self = of(ctx.?);
        const what = self.naming;
        const typed = self.field.text();
        // The ending alone would be a hidden file.
        const plain = what == .new_file and std.mem.eql(u8, typed, text_ending);
        const text = if (plain) "New file" ++ text_ending else typed;
        if (what == .rename and std.mem.eql(u8, text, self.renaming)) return self.endNaming();
        if (names.wrong(text)) |bad| return self.tell("That name will not do", text, names.why(bad));
        const a = self.fresh(switch (what) {
            .rename => .rename,
            .new_file => .make_file,
            else => .make_dir,
        });
        const from = if (what == .rename) names.join(a, self.path.items, self.renaming) catch return else "";
        self.job.append(a, .{ .from = from, .to = (if (plain and self.taken(text) != null) self.free(a, text) else names.join(a, self.path.items, text) catch null) orelse return }) catch return;
        self.endNaming();
        self.start();
    }

    // ---- jobs ------------------------------------------------------------------------------

    fn start(self: *Window) void {
        if (self.job.items.len == 0) return;
        self.failures = 0;
        self.first_failure.clearRetainingCapacity();
        self.host.vt.start(self.host.ctx, .{ .kind = self.kind, .items = self.job.items }) catch |e| {
            var b: [200]u8 = undefined;
            return self.tell("Nothing was done", "", jobs.explain(&b, e, ""));
        };
        self.busy = true;
        self.relabel();
        self.begun(0);
    }

    /// The name of the thing item `i` is about.
    fn subject(self: *const Window, i: usize) []const u8 {
        if (i >= self.job.items.len) return "";
        const it = self.job.items[i];
        return names.base(if (it.from.len > 0) it.from else it.to);
    }

    pub fn begun(self: *Window, i: usize) void {
        if (!self.busy) return;
        const verb = switch (self.kind) {
            .copy => "Copying",
            .move => "Moving",
            .trash => "Moving to the trash:",
            .restore => "Putting back",
            .erase => "Deleting",
            .rename => "Renaming",
            .make_dir, .make_file => "Making",
        };
        var b: [names.max_shown + 3]u8 = undefined;
        self.say("{s} {s} ({d} of {d})", .{ verb, self.short(&b, self.subject(i)), i + 1, self.job.items.len });
    }

    pub fn failed(self: *Window, i: usize, why: []const u8) void {
        self.failures += 1;
        if (self.failures > 1) return;
        var b: [names.max_shown + 3]u8 = undefined;
        self.first_failure.print(self.allocator, "{s}\n{s}", .{ self.short(&b, self.subject(i)), why }) catch {};
    }

    pub fn finished(self: *Window, stopped: bool) void {
        if (!self.busy) return;
        self.busy = false;
        self.relabel();
        const one = self.job.items.len == 1;
        // What was cut is somewhere else now, or was told of.
        if (self.kind == .move) {
            for (self.held.items) |h| self.allocator.free(h);
            self.held.clearRetainingCapacity();
        }
        // To what is new, or to where the old one was.
        const keep: ?[]const u8 = switch (self.kind) {
            .copy, .move, .rename, .make_dir, .make_file => names.base(self.job.items[self.job.items.len - 1].to),
            else => null,
        };
        if (!self.reading) self.again(if (self.failures == 0 and !stopped) keep else null);
        if (stopped) return self.say("Stopped. What was done stays done.", .{});
        if (self.failures == 0) return;
        const more = self.failures - 1;
        const text = if (more == 0)
            std.fmt.bufPrint(&self.text_buf, "{s}", .{self.first_failure.items})
        else
            std.fmt.bufPrint(&self.text_buf, "{s}\nAnd {d} more.", .{ self.first_failure.items, more });
        self.ask(.told, if (one) "That was not done" else "Not everything was done", text catch return, &.{"Close"}, 0);
    }

    // ---- events ----------------------------------------------------------------------------

    fn of(ctx: *anyopaque) *Window {
        return @ptrCast(@alignCast(ctx));
    }
    /// A button that was clicked does not keep the keys: they are for the files, as Delete is
    /// wherever they are.
    fn keysBack(self: *Window) void {
        if (self.ui.n_overlays == 0 and self.naming == .none and !self.typing_address) self.ui.setFocus(self.kids[1]);
    }
    fn upClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self = of(ctx.?);
        self.endAddress();
        self.goUp();
        self.keysBack();
    }
    fn actionsClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self = of(ctx.?);
        self.keysBack();
        if (self.busy) {
            self.say("Stopping\u{2026}", .{});
            return self.host.vt.stop(self.host.ctx);
        }
        if (self.reading) return self.closeReader();
        const r = self.actions.node.bounds;
        self.openMenu(r.x, @intCast(r.bottom() + 4), null);
    }
    fn menuAt(ctx: *anyopaque, row: ?usize, x: i32, y: i32) void {
        of(ctx).openMenu(x, y, row);
    }
    fn menuChosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        const self = of(ctx.?);
        if (self.acts[i] == .terminal) return self.terminal(self.menu_folder);
        self.do(self.acts[i]);
    }
    fn answered(ctx: ?*anyopaque, _: *zui.Ui, button: usize) void {
        const self = of(ctx.?);
        const what = self.asking;
        self.asking = .none;
        switch (what) {
            .none, .told => {},
            .conflict => self.conflictAnswered(button),
            .erase => if (button == 0) self.selectedJob(.erase),
        }
    }
    fn selectionChanged(ctx: *anyopaque) void {
        of(ctx).endAddress();
        of(ctx).count();
    }
    fn nowMs(ctx: *anyopaque) u64 {
        const self = of(ctx);
        return self.host.vt.now(self.host.ctx);
    }
    const address_callbacks: address.Address.Callbacks = .{ .go = goTo, .fold = unfold, .edit = typeAddress };
    const callbacks: rows.Rows.Callbacks = .{ .open = opened, .menu = menuAt, .changed = selectionChanged, .now = nowMs };

    fn closing(ctx: *anyopaque) void {
        const self = of(ctx);
        // A job is stopped as the button does it, and tidies up without the window.
        if (self.busy) self.host.vt.stop(self.host.ctx);
        self.quit = true;
    }

    fn key(ctx: *anyopaque, k: zui.event.Key) bool {
        const self = of(ctx);
        if (self.ui.n_overlays > 0) return false;
        const letter: u8 = if (k.sym < 128) std.ascii.toLower(@intCast(k.sym)) else 0;
        // A click elsewhere took the keys from the field.
        if (self.typing_address and !self.address_field.node.focused) self.endAddress();
        if (self.typing_address or self.naming != .none) {
            const insert_key = 0xff63;
            if ((k.mods.ctrl and letter == 'v') or (k.mods.shift and k.sym == insert_key)) {
                self.want_paste = true;
                return true;
            }
        }
        if (self.typing_address) {
            if (k.mods.ctrl and letter == 'c') self.copyAddress() else if (k.mods.ctrl and letter == 'l') self.address_field.selectAll(&self.ui) else switch (k.sym) {
                sym.escape => self.endAddress(),
                // There is nothing here to go to by it, and the field would stay behind.
                sym.tab, sym.iso_left_tab => {},
                else => return false,
            }
            return true;
        }
        if (self.naming != .none) {
            if (k.sym != sym.escape) return false;
            self.endNaming();
            return true;
        }
        if (k.mods.super) return false;
        if (k.mods.ctrl and !k.mods.alt and letter == 'l') {
            typeAddress(self);
            return true;
        }
        if (self.reading) {
            if (k.sym != sym.escape and k.sym != sym.backspace) return false;
            self.closeReader();
            return true;
        }
        const f1 = 0xffbe;
        const act: Act = if (k.mods.ctrl and k.mods.alt and letter == 't') .terminal else if (k.mods.ctrl) switch (letter) {
            'a' => .all,
            'c' => .copy,
            'x' => .cut,
            'v' => .paste,
            'h' => .hidden,
            'n' => if (k.mods.shift) .new_file else .new_folder,
            else => return false,
        } else if (k.mods.alt) (if (k.sym == sym.up) .up else if (k.sym == sym.home) .home else return false) else switch (k.sym) {
            sym.backspace => .up,
            // Only ever to the trash, or from it with a question.
            sym.delete => .delete,
            f1 + 1 => .rename,
            f1 + 4 => .refresh,
            else => return false,
        };
        self.do(act);
        return true;
    }
};
