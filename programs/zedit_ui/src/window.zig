//! The window: a text, what can be done with it, and the questions before any of it is lost. The
//! file is reached through `file.Env`; what else a program needs of the system is in `Host`.

const std = @import("std");
const zui = @import("zui");
const core = @import("zedit").core;
const client = @import("zcomp_client");
const files = @import("zfiles_ui");
const names = files.names;
const fit = files.rows.fit;
const area_mod = @import("area.zig");
const Area = area_mod.Area;
const file_mod = @import("file.zig");
const File = file_mod.File;
const View = @import("view.zig").View;
const w = zui.widgets;
const sym = zui.event.sym;

pub const Host = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        /// Another window with an empty text. False: there is none.
        another: *const fn (*anyopaque) bool,
        /// The user's `view.path`; empty without it.
        remembered: *const fn (*anyopaque, buf: *[view_max]u8) []const u8,
        /// Write it anew. False: it could not be written.
        remember: *const fn (*anyopaque, text: []const u8) bool,
        /// Milliseconds, from anywhere.
        now: *const fn (*anyopaque) u64,
    };
};

const Act = enum { save, save_as, another, reload, undo, redo, cut, copy, paste, all, find, replace, go_to, wrap, numbers, larger, smaller, usual, close };
/// Bytes searched between two looks at the keyboard.
const search_slice = 4 << 20;
const ending = ".txt";
pub const view_max = @import("view.zig").max;

pub const Window = struct {
    ui: zui.Ui = undefined,
    gpa: std.mem.Allocator,
    host: Host,
    /// For "~", and where a new file is offered to go.
    home: []const u8,
    file: File = undefined,
    area: Area,

    root: w.Box = .{ .padding = 8, .spacing = 8 },
    bar: w.Box = .{ .dir = .horizontal },
    name: w.Label = .{ .text = "" },
    save_button: w.Button = .{ .label = "Save" },
    find_button: w.Button = .{ .label = "Find" },
    actions: w.Button = .{ .label = "Actions" },
    foot: w.Box = .{ .dir = .horizontal },
    foot_sizes: [2]zui.layout.Constraint = .{ .{ .flex = 1 }, .{ .fixed = 0 } },
    status: w.Label = .{ .text = "", .ink = .ink2 },
    state: w.Label = .{ .text = "", .ink = .ink2 },
    /// In place of the status while something is asked for that has to be typed.
    prompt: w.Label = .{ .text = "" },
    field: w.TextField = .{},
    asking_row: w.Box = .{ .dir = .horizontal },
    asking_sizes: [2]zui.layout.Constraint = .{ .{ .fixed = 0 }, .{ .flex = 1 } },
    asking_kids: [2]zui.Widget = undefined,
    asks_for: enum { nothing, place, line } = .nothing,
    /// What is typed to replace with, as zedit has it.
    template: std.heap.ArenaAllocator,
    finding: w.Box = .{ .dir = .horizontal },
    query: w.TextField = .{ .placeholder = "Find" },
    previous: w.Button = .{ .label = "Previous" },
    next: w.Button = .{ .label = "Next" },
    find_open: bool = false,
    replacing: w.Box = .{ .dir = .horizontal },
    with: w.TextField = .{ .placeholder = "Replace with" },
    one: w.Button = .{ .label = "Replace" },
    every: w.Button = .{ .label = "Replace all" },
    /// Only while `find_open`.
    replace_open: bool = false,
    with_kids: [3]zui.Widget = undefined,
    bar_kids: [4]zui.Widget = undefined,
    foot_kids: [2]zui.Widget = undefined,
    find_kids: [3]zui.Widget = undefined,
    kids: [5]zui.Widget = undefined,
    heights: [5]zui.layout.Constraint = undefined,

    menu: w.Menu = .{ .items = &.{} },
    items: [16]w.MenuItem = undefined,
    acts: [16]Act = undefined,
    dialog: w.Dialog = .{ .title = "", .message = "", .buttons = &.{} },
    asking: enum { nothing, told, refused, close, theirs, replace, restore } = .nothing,
    /// The window closes once the text is saved.
    closes: bool = false,
    /// Where the text is to be saved, while it is asked whether what is there may go.
    target: ?[]u8 = null,

    regex: ?core.regex.Regex = null,
    finder: ?core.search.Finder = null,
    replacer: ?core.search.Replacer = null,
    /// Lengths of what is replaced, and with what.
    query_len: usize = 0,
    with_len: usize = 0,
    /// What `find` found last, for as long as nothing else is selected.
    match: ?core.Selection = null,
    /// Where a search for what is being typed begins.
    find_from: u64 = 0,

    /// The process's own `App` callback, called with `self`.
    on_copy: ?*const fn (*anyopaque, i32) void = null,
    quit: bool = false,

    /// Something was said, and stays until something else happens; else the status is the cursor's place.
    said: bool = false,
    name_buf: [names.max_shown + 3]u8 = undefined,
    status_buf: [300]u8 = undefined,
    text_buf: [names.max_shown + 600]u8 = undefined,
    title_buf: [240]u8 = undefined,
    title_sum: u64 = 0,

    /// `self` stays where it is afterwards, and so does `home`.
    pub fn init(self: *Window, gpa: std.mem.Allocator, host: Host, env: file_mod.Env, home: []const u8) !void {
        self.* = .{ .gpa = gpa, .host = host, .home = home, .template = .init(gpa), .area = .{ .doc = &self.file.doc, .gpa = gpa, .ctx = self, .cb = &area_callbacks, .limit = file_mod.largest } };
        try self.file.init(gpa, env);
        errdefer self.file.deinit();
        inline for (.{ &self.save_button, &self.find_button, &self.actions, &self.previous, &self.next, &self.one, &self.every }, .{ saveClicked, findClicked, actionsClicked, previousClicked, nextClicked, oneClicked, everyClicked }) |b, f| b.on_click = .{ .ctx = self, .f = f };
        self.menu.on_activate = .{ .ctx = self, .f = chosen };
        self.dialog.on_result = .{ .ctx = self, .f = answered };
        self.field.on_submit = .{ .ctx = self, .f = typed };
        self.bar_kids = .{ self.name.widget(), self.find_button.widget(), self.save_button.widget(), self.actions.widget() };
        self.bar.kids = &self.bar_kids;
        self.bar.constraints = &.{ .{ .flex = 1 }, .{ .fixed = 56 }, .{ .fixed = 60 }, .{ .fixed = 84 } };
        self.foot_kids = .{ self.status.widget(), self.state.widget() };
        self.foot.kids = &self.foot_kids;
        self.foot.constraints = &self.foot_sizes;
        self.asking_kids = .{ self.prompt.widget(), self.field.widget() };
        self.asking_row.kids = &self.asking_kids;
        self.asking_row.constraints = &self.asking_sizes;
        self.find_kids = .{ self.query.widget(), self.previous.widget(), self.next.widget() };
        self.finding.kids = &self.find_kids;
        self.finding.constraints = &.{ .{ .flex = 1 }, .{ .fixed = 84 }, .{ .fixed = 60 } };
        self.with_kids = .{ self.with.widget(), self.one.widget(), self.every.widget() };
        self.replacing.kids = &self.with_kids;
        self.replacing.constraints = &.{ .{ .flex = 1 }, .{ .fixed = 84 }, .{ .fixed = 100 } };
        self.arrange();
        try self.ui.init(gpa, try zui.Theme.standard(gpa), self.root.widget());
        self.ui.setFocus(self.area.widget());
        var b: [view_max]u8 = undefined;
        const view = View.of(host.vt.remembered(host.ctx, &b));
        self.area.wrap = view.wrap;
        self.area.numbers = view.numbers;
        self.area.size = view.size;
        self.area.reset();
        self.relabel();
    }

    /// What the user chose holds for the next windows, too.
    fn remember(self: *Window) void {
        var b: [view_max]u8 = undefined;
        const a = &self.area;
        const text = (View{ .wrap = a.wrap, .numbers = a.numbers, .size = a.size }).in(self.gpa, self.host.vt.remembered(self.host.ctx, &b)) catch return;
        defer self.gpa.free(text);
        if (!self.host.vt.remember(self.host.ctx, text)) self.say("This choice cannot be remembered: its file could not be written.", .{});
    }

    pub fn deinit(self: *Window) void {
        self.endFind();
        self.dropTarget();
        self.template.deinit();
        self.area.deinit();
        self.file.deinit();
        self.ui.deinit();
    }

    pub fn options(self: *Window) client.Options {
        return .{ .title = "Text editor", .name = "text", .width = 720, .height = 520, .min_width = 420, .min_height = 280, .on_key = key, .on_close = closing, .close_state = closeState, .on_focus = focus, .on_copy = self.on_copy, .ctx = self };
    }

    /// The parts of the window, from the top.
    fn arrange(self: *Window) void {
        var n: usize = 0;
        const last = if (self.asks_for != .nothing) self.asking_row.widget() else self.foot.widget();
        for ([_]?zui.Widget{ self.bar.widget(), self.area.widget(), if (self.find_open) self.finding.widget() else null, if (self.find_open and self.replace_open) self.replacing.widget() else null, last }) |k| if (k) |x| {
            self.kids[n] = x;
            self.heights[n] = if (n == 1) .{ .flex = 1 } else .{ .fixed = 32 };
            n += 1;
        };
        self.root.kids = self.kids[0..n];
        self.root.constraints = self.heights[0..n];
    }

    fn rearrange(self: *Window, keys: zui.Widget) void {
        self.arrange();
        self.ui.relayout();
        self.ui.setFocus(keys);
        self.area.refresh();
    }

    // ---- opening ---------------------------------------------------------------------------

    /// Show the file at `path`, which need not be there yet. The window is new.
    pub fn open(self: *Window, path: []const u8) void {
        self.file.open(path) catch |e| return self.askAbout(.refused, "This file cannot be opened", names.base(path), "{s}", .{file_mod.explain(e)}, &.{"Close"}, 0);
        self.opened();
    }

    /// Offer what earlier windows left unsaved: `left` are the names in the state folder. One
    /// question at a time: the next window offers the next.
    pub fn openLeft(self: *Window, left: []const []const u8) !void {
        for (left) |l| if (std.mem.endsWith(u8, l, ".journal") and self.file.openLeft(l)) return self.opened();
        // What was tried last is not what this window is for.
        const env = self.file.env;
        self.file.deinit();
        try self.file.init(self.gpa, env);
        self.opened();
    }

    fn opened(self: *Window) void {
        self.said = false;
        self.area.read_only = self.file.read_only;
        self.area.reset();
        self.relabel();
        if (self.file.env.state_dir == null) self.say("Unsaved text is lost if this machine stops: there is no folder to keep it in.", .{});
        if (self.file.journal.in_use) self.say("This file is being changed in another window, too.", .{});
        if (self.file.offers()) return self.askAbout(.restore, "Restore unsaved text?", self.called(), "It was changed here before and not saved.", .{}, &.{ "Restore", "Throw away", "Later" }, 0);
        if (self.file.found != null) self.say("Unsaved text of an older version of this file is kept in {s}.", .{self.file.env.state_dir.?});
    }

    /// The name of the file, as it is.
    fn called(self: *const Window) []const u8 {
        return if (self.file.path) |p| names.base(p) else "New text";
    }

    // ---- words -----------------------------------------------------------------------------

    fn say(self: *Window, comptime fmt: []const u8, args: anytype) void {
        self.said = true;
        self.status.setText(std.fmt.bufPrint(&self.status_buf, fmt, args) catch "");
    }

    /// The labels, as things are now. It is done after every key.
    fn relabel(self: *Window) void {
        if (!self.said) {
            const at = self.area.place();
            self.status.setText((if (at.col) |c| std.fmt.bufPrint(&self.status_buf, "Line {d}, character {d}", .{ at.line, c }) else std.fmt.bufPrint(&self.status_buf, "Line {d}", .{at.line})) catch "");
        }
        const f = &self.file;
        const state = switch (f.changed) {
            .yes => "Changed on the disk",
            .gone => "Gone from the disk",
            .no => if (f.read_only) "Read only" else if (f.unsaved()) "Not saved" else if (f.identity != null) "Saved" else "New",
        };
        if (!std.mem.eql(u8, state, self.state.text)) {
            self.state.text = state;
            self.foot_sizes[1] = .{ .fixed = self.state.measure(&self.ui).w };
            self.foot.layout(&self.ui, self.foot.node.bounds);
            self.foot.node.invalidate();
        }
        var b: [names.max_shown + 3]u8 = undefined;
        const name = self.pathFor(&b);
        if (std.mem.eql(u8, name, self.name.text)) return;
        @memcpy(self.name_buf[0..name.len], name);
        self.name.setText(self.name_buf[0..name.len]);
    }

    /// The file's path, without its first folders if they have no room: the end says more.
    fn pathFor(self: *Window, b: *[names.max_shown + 3]u8) []const u8 {
        var s: [names.max_shown]u8 = undefined;
        const room: f32 = @floatFromInt(@max(40, self.name.node.bounds.w));
        const whole = self.file.path orelse return "New text";
        var rest = whole;
        while (true) {
            const safe = names.safe(&s, rest);
            const shown = if (rest.len == whole.len) fit(&self.ui, safe, room, b) else dots: {
                var c: [names.max_shown + 3]u8 = undefined;
                const d = std.fmt.bufPrint(&c, "\u{2026}{s}", .{safe}) catch safe;
                break :dots fit(&self.ui, d[0..@min(d.len, names.max_shown)], room, b);
            };
            const next_part = std.mem.indexOfScalarPos(u8, rest, @min(1, rest.len), '/');
            // What `fit` cut ends in dots; what it did not is where it was.
            if (next_part == null or !std.mem.endsWith(u8, shown, "\u{2026}")) {
                if (shown.ptr != b) std.mem.copyForwards(u8, b, shown);
                return b[0..shown.len];
            }
            rest = rest[next_part.?..];
        }
    }

    /// The window's title, once after each change; null otherwise.
    pub fn newTitle(self: *Window) ?[]const u8 {
        var b: [200]u8 = undefined;
        const t = std.fmt.bufPrint(&self.title_buf, "{s}{s}", .{ names.safe(&b, self.called()), if (self.file.unsaved()) " (not saved)" else "" }) catch return null;
        const sum = std.hash.Wyhash.hash(1, t);
        if (sum == self.title_sum) return null;
        self.title_sum = sum;
        return t;
    }

    /// Ask or tell something about the file `name`.
    fn askAbout(self: *Window, what: @TypeOf(self.asking), title: []const u8, name: []const u8, comptime fmt: []const u8, args: anytype, buttons: []const []const u8, default: usize) void {
        if (self.ui.isOpen(self.dialog.widget())) return;
        var s: [names.max_shown]u8 = undefined;
        var b: [names.max_shown + 3]u8 = undefined;
        self.dialog.message = std.fmt.bufPrint(&self.text_buf, "{s}\n" ++ fmt, .{fit(&self.ui, names.safe(&s, name), 250, &b)} ++ args) catch "";
        self.dialog.title = title;
        self.dialog.buttons = buttons;
        self.dialog.default = default;
        self.asking = what;
        self.dialog.open(&self.ui);
    }

    // ---- saving and closing ----------------------------------------------------------------

    fn save(self: *Window, over: bool) void {
        if (self.target == null and (self.file.read_only or self.file.path == null)) return self.askPlace();
        self.endFind();
        self.file.doc.closeGroup();
        self.file.save(.{ .to = self.target, .over = over }) catch |e| {
            if (e == error.ChangedOnDisk) return if (self.target == null) self.askTheirs() else self.askReplace();
            const name = names.base(self.target orelse self.file.path.?);
            self.askAbout(.told, "Not saved", name, "{s}{s}", .{ file_mod.explain(e), if (e == error.Damaged) "" else " Your text is still here, and the file is as it was." }, &.{"Close"}, 0);
            self.closes = false;
            self.dropTarget();
            return self.relabel();
        };
        self.dropTarget();
        self.area.read_only = self.file.read_only;
        self.said = false;
        if (self.closes) self.quit = true;
        self.relabel();
    }

    fn dropTarget(self: *Window) void {
        if (self.target) |t| self.gpa.free(t);
        self.target = null;
    }

    fn askTheirs(self: *Window) void {
        self.askAbout(.theirs, "Changed by somebody else", self.called(), "The file is not as it was when you opened it. \"Keep mine\" writes over it. \"Load theirs\" can be undone here.", .{}, &.{ "Keep mine", "Load theirs", "Cancel" }, 2);
    }

    fn askReplace(self: *Window) void {
        self.askAbout(.replace, "Replace the file?", names.base(self.target.?), "There is a file of that name. What is in it will be gone.", .{}, &.{ "Replace", "Cancel" }, 1);
    }

    fn reload(self: *Window) void {
        if (self.file.path == null) return;
        self.endFind();
        const line = self.area.place().line;
        self.file.reload(self.area.sel) catch |e| return self.askAbout(.told, "The file cannot be loaded", self.called(), "{s}", .{file_mod.explain(e)}, &.{"Close"}, 0);
        self.area.read_only = self.file.read_only;
        self.area.reset();
        self.area.goTo(line);
        self.say("Loaded from the disk. Undo brings back what was here.", .{});
        self.relabel();
    }

    fn close(self: *Window) void {
        if (self.ui.isOpen(self.menu.widget())) self.menu.close(&self.ui);
        if (self.ui.n_overlays > 0) return;
        if (!self.file.unsaved()) {
            self.file.forget();
            self.quit = true;
            return;
        }
        self.askAbout(.close, "Save before closing?", self.called(), "What you changed is not saved.", .{}, &.{ "Save", "Don't save", "Cancel" }, 0);
    }

    /// The session ends, or the program is told to: what is unsaved is kept for the next time.
    pub fn stopping(self: *Window) void {
        self.file.keepAll();
    }

    // ---- what has to be typed --------------------------------------------------------------

    fn askFor(self: *Window, what: @TypeOf(self.asks_for), words: []const u8) void {
        self.asks_for = what;
        self.field.placeholder = words;
        self.prompt.text = words;
        self.asking_sizes[0] = .{ .fixed = self.prompt.measure(&self.ui).w };
    }

    fn askPlace(self: *Window) void {
        self.endFind();
        self.askFor(.place, "Save as");
        // Spelled out as it is shown, for the field takes no character that does not show.
        var b: [zui.edit.Edit.capacity]u8 = undefined;
        if (self.file.path) |p| self.field.setText(names.safe(&b, p)) else {
            self.field.setText(names.safe(&b, std.mem.trimEnd(u8, self.home, "/")));
            self.field.insert(&self.ui, "/" ++ ending);
            for (0..ending.len) |_| _ = self.field.edit.left();
        }
        self.rearrange(self.field.widget());
        // How much of it is seen goes by the width it has now.
        self.field.scroll = 0;
        self.field.insert(&self.ui, "");
    }

    fn askLine(self: *Window) void {
        self.askFor(.line, "Go to line");
        self.field.setText("");
        self.rearrange(self.field.widget());
    }

    fn endField(self: *Window) void {
        if (self.asks_for == .nothing) return;
        self.asks_for = .nothing;
        self.rearrange(self.area.widget());
        self.relabel();
    }

    fn typed(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self = of(ctx.?);
        const text = self.field.text();
        switch (self.asks_for) {
            .nothing => {},
            .line => {
                const line = std.fmt.parseInt(u64, std.mem.trim(u8, text, " "), 10) catch return self.field.selectAll(&self.ui);
                self.endField();
                self.area.goTo(line);
            },
            .place => {
                var b: [files.address.max]u8 = undefined;
                const here = if (self.file.path) |p| names.parent(p) else self.home;
                const path = files.address.resolve(&b, text, here, self.home) orelse "/";
                const name = names.base(path);
                const unnamed = std.mem.endsWith(u8, text, "/") or (self.file.path == null and std.mem.eql(u8, name, ending));
                const same = if (self.file.path) |p| std.mem.eql(u8, p, path) else false;
                // Its own name it may keep, whatever is in it.
                const bad: ?[]const u8 = if (unnamed) "Give it a name." else if (same) null else if (names.wrong(name)) |x| names.why(x) else null;
                if (bad) |why| return self.askAbout(.told, "That name will not do", text, "{s}", .{why}, &.{"Close"}, 0);
                self.dropTarget();
                self.target = self.gpa.dupe(u8, path) catch return;
                self.endField();
                self.save(false);
            },
        }
    }

    // ---- finding ---------------------------------------------------------------------------

    fn openFind(self: *Window) void {
        self.endField();
        const s = self.area.sel;
        var b: [200]u8 = undefined;
        const n = self.file.doc.text.copy(s.from(), b[0..@intCast(@min(b.len, s.to() - s.from()))]);
        if (n > 0 and n < b.len and names.plain(b[0..n])) self.query.setText(b[0..n]);
        self.query.scroll = 0;
        self.find_from = s.from();
        self.find_open = true;
        self.rearrange(self.query.widget());
        self.query.selectAll(&self.ui);
        self.area.reveal();
        self.area.refresh();
    }

    fn closeFind(self: *Window) void {
        self.endFind();
        self.find_open = false;
        self.replace_open = false;
        self.rearrange(self.area.widget());
    }

    fn endFind(self: *Window) void {
        if (self.replacer) |*r| {
            // What was replaced so far is put back.
            r.cancel(&self.file.doc);
            r.deinit();
        }
        self.replacer = null;
        if (self.finder) |*f| f.deinit();
        self.finder = null;
        if (self.regex) |*r| r.deinit();
        self.regex = null;
    }

    fn find(self: *Window, from: u64, direction: core.search.Direction) void {
        self.endFind();
        self.said = false;
        self.relabel();
        if (self.query.text().len == 0) return;
        self.regex = core.regex.Regex.compile(self.gpa, self.query.text(), .{ .literal = true, .ignore_case = true }) catch return self.say("That cannot be searched for.", .{});
        self.finder = core.search.Finder.init(self.gpa, &self.regex.?, &self.file.doc.text, from, direction) catch {
            self.endFind();
            return self.say("There is not enough memory.", .{});
        };
        self.search();
    }

    fn search(self: *Window) void {
        const f = &(self.finder orelse return);
        switch (f.run(&self.file.doc.text, search_slice)) {
            .paused => if (!self.said) self.say("Searching\u{2026} Esc stops.", .{}),
            .none => {
                self.endFind();
                self.say("Not found.", .{});
            },
            .found => |m| {
                const round = f.wrapped;
                const forward = f.direction == .forward;
                self.endFind();
                self.area.select(.{ .anchor = m.start, .head = m.end });
                self.match = self.area.sel;
                self.find_from = m.start;
                if (round) self.say("{s}", .{if (forward) "From the beginning again." else "From the end again."});
            },
        }
    }

    fn findNext(self: *Window, direction: core.search.Direction) void {
        if (!self.find_open) return self.openFind();
        self.find(if (direction == .forward) self.area.sel.to() else self.area.sel.from(), direction);
    }

    fn openReplace(self: *Window) void {
        if (self.file.read_only) return refused(self, .read_only);
        self.replace_open = true;
        self.openFind();
    }

    /// What was found gives way to what is typed for it, and the next is found. Nothing found yet: that first.
    fn replaceOne(self: *Window) void {
        if (self.file.read_only) return refused(self, .read_only);
        const found = if (self.match) |m| std.meta.eql(m, self.area.sel) and !m.isEmpty() else false;
        if (found) {
            self.file.doc.closeGroup();
            self.area.insert(self.with.text(), .other);
            self.file.doc.closeGroup();
            // It was refused, and that is said.
            if (self.said) return;
        }
        self.findNext(.forward);
    }

    fn replaceEvery(self: *Window) void {
        if (self.file.read_only) return refused(self, .read_only);
        self.endFind();
        self.said = false;
        if (self.query.text().len == 0) return;
        self.regex = core.regex.Regex.compile(self.gpa, self.query.text(), .{ .literal = true, .ignore_case = true }) catch return self.say("That cannot be searched for.", .{});
        // As it is typed: nothing in it stands for anything else.
        _ = self.template.reset(.retain_capacity);
        // A copy, for the field can be typed in meanwhile.
        const with = self.template.allocator().dupe(u8, self.with.text()) catch return refused(self, .no_memory);
        const template = core.regex.Template.parse(self.template.allocator(), with, true, self.regex.?.groups) catch return refused(self, .no_memory);
        self.replacer = core.search.Replacer.init(self.gpa, &self.regex.?, template) catch return refused(self, .no_memory);
        self.with_len = with.len;
        self.query_len = self.query.text().len;
        self.goOn();
    }

    /// Bytes to go through at a time where `query` bytes give way to `with`: no more than makes one largest text.
    pub fn replaceSlice(query: usize, with: usize) usize {
        return @min(search_slice, file_mod.largest / @max(1, with) * query + 1);
    }

    /// Replace some more.
    fn goOn(self: *Window) void {
        const r = &(self.replacer orelse return);
        const d = &self.file.doc;
        const done = switch (r.run(d, replaceSlice(self.query_len, self.with_len), self.area.sel) catch {
            // The text is as it was.
            r.deinit();
            self.replacer = null;
            self.endFind();
            return refused(self, .no_memory);
        }) {
            .working => if (r.bytes.items.len > file_mod.largest) {
                self.endFind();
                self.area.moved();
                return refused(self, .too_large);
            } else return if (!self.said) self.say("Replacing\u{2026} Esc stops.", .{}),
            .done => |n| n,
        };
        r.deinit();
        self.replacer = null;
        if (d.len() > file_mod.largest) {
            _ = d.undo() catch {};
            self.area.moved();
            return refused(self, .too_large);
        }
        self.area.moved();
        if (done == 0) self.say("Not found.", .{}) else self.say("{d} replaced.", .{done});
    }

    // ---- time ------------------------------------------------------------------------------

    /// Milliseconds until `tick` has something to do; null: nothing is waiting.
    pub fn wait(self: *const Window, now: u64) ?u64 {
        if (self.finder != null or self.replacer != null) return 0;
        const due = self.file.due(now);
        return if (self.area.pulls()) @min(due orelse area_mod.drag_ms, area_mod.drag_ms) else due;
    }

    pub fn tick(self: *Window, now: u64) void {
        if (self.finder != null) self.search();
        if (self.replacer != null) self.goOn();
        if (self.area.pulls()) self.area.pull();
        if (self.file.due(now) != 0) return;
        const failed = self.file.journal.failure != null;
        self.file.keep(now);
        if (self.file.journal.failure) |e| if (!failed) self.say("What is unsaved cannot be kept. {s}", .{file_mod.explain(e)});
        if (self.file.look()) self.relabel();
    }

    // ---- what can be done ------------------------------------------------------------------

    fn do(self: *Window, act: Act) void {
        const a = &self.area;
        switch (act) {
            .save => self.save(false),
            .save_as => self.askPlace(),
            .another => if (!self.host.vt.another(self.host.ctx)) self.say("Another window could not be opened.", .{}),
            .reload => self.reload(),
            .undo => a.undo(false),
            .redo => a.undo(true),
            .cut => a.copy(true),
            .copy => a.copy(false),
            .paste => a.want_paste = true,
            .all => a.all(),
            .find => self.openFind(),
            .replace => self.openReplace(),
            .go_to => self.askLine(),
            .wrap => {
                a.wrap = !a.wrap;
                a.relaid();
                self.remember();
            },
            .numbers => {
                a.numbers = !a.numbers;
                a.relaid();
                self.remember();
            },
            .larger, .smaller, .usual => {
                a.resizeText(switch (act) {
                    .larger => a.size + 1,
                    .smaller => a.size -| 1,
                    else => area_mod.usual_size,
                });
                self.remember();
            },
            .close => self.close(),
        }
    }

    const Entry = struct { Act, []const u8, bool };

    fn openMenu(self: *Window, x: i32, y: i32, entries: []const Entry) void {
        for (entries, 0..) |e, i| {
            self.acts[i] = e[0];
            self.items[i] = .{ .label = e[1], .enabled = e[2] };
        }
        self.menu.items = self.items[0..entries.len];
        self.menu.open(&self.ui, x, y);
    }

    fn allActions(self: *Window) void {
        const a = &self.area;
        const r = self.actions.node.bounds;
        const can = !self.file.read_only;
        self.openMenu(r.x, @intCast(r.bottom() + 4), &.{
            .{ .save, "Save", can },
            .{ .save_as, "Save as\u{2026}", true },
            .{ .reload, "Load from the disk", self.file.path != null },
            .{ .another, "New window", true },
            .{ .go_to, "Go to line\u{2026}", true },
            .{ .wrap, if (a.wrap) "Don't wrap lines" else "Wrap lines", true },
            .{ .numbers, if (a.numbers) "Hide line numbers" else "Show line numbers", true },
            .{ .larger, "Larger text", a.size + 1 < area_mod.sizes.len },
            .{ .smaller, "Smaller text", a.size > 0 },
            .{ .close, "Close", true },
        });
    }

    fn menuAt(ctx: *anyopaque, x: i32, y: i32) void {
        const self = of(ctx);
        if (self.ui.n_overlays > 0) return;
        const d = &self.file.doc;
        const can = !self.file.read_only;
        const some = !self.area.sel.isEmpty();
        self.openMenu(x, y, &.{
            .{ .undo, "Undo", can and d.canUndo() },
            .{ .redo, "Redo", can and d.canRedo() },
            .{ .cut, "Cut", can and some },
            .{ .copy, "Copy", some },
            .{ .paste, "Paste", can },
            .{ .all, "Select all", d.len() > self.area.origin },
            .{ .find, "Find\u{2026}", true },
            .{ .replace, "Replace\u{2026}", can },
        });
    }

    /// What the user pasted has come: to where the keys are.
    pub fn pasted(self: *Window, text: []const u8) void {
        if (self.ui.n_overlays > 0) return;
        const f = self.typingIn() orelse return self.area.paste(text);
        f.insert(&self.ui, text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len]);
        if (f == &self.query) self.find(self.find_from, .forward);
    }

    fn typingIn(self: *Window) ?*w.TextField {
        if (self.asks_for != .nothing and self.field.node.focused) return &self.field;
        if (!self.find_open) return null;
        return if (self.query.node.focused) &self.query else if (self.replace_open and self.with.node.focused) &self.with else null;
    }

    // ---- events ----------------------------------------------------------------------------

    fn of(ctx: *anyopaque) *Window {
        return @ptrCast(@alignCast(ctx));
    }

    const area_callbacks: Area.Callbacks = .{ .changed = changed, .refused = refused, .menu = menuAt, .now = nowMs };

    fn nowMs(ctx: *anyopaque) u64 {
        const self = of(ctx);
        return self.host.vt.now(self.host.ctx);
    }

    fn changed(ctx: *anyopaque) void {
        const self = of(ctx);
        // A search goes by a text that stays as it is.
        self.endFind();
        self.said = false;
        self.file.keep(nowMs(ctx));
        self.relabel();
    }

    fn refused(ctx: *anyopaque, why: Area.Problem) void {
        of(ctx).say("{s}", .{switch (why) {
            .read_only => "You may not write to this file. \"Save as\" makes a copy that you can change.",
            .too_large => std.fmt.comptimePrint("The text would be too large: {d} MB is the most.", .{file_mod.largest >> 20}),
            .no_memory => "There is not enough memory for that.",
            .not_text => "What was copied is not text.",
        }});
    }

    /// A button that was clicked does not keep the keys: they are for the text.
    fn keysBack(self: *Window) void {
        if (self.ui.n_overlays == 0 and self.asks_for == .nothing) self.ui.setFocus(self.area.widget());
    }
    fn saveClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self = of(ctx.?);
        self.endField();
        self.keysBack();
        self.do(.save);
    }
    fn findClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self = of(ctx.?);
        if (self.find_open) self.closeFind() else self.openFind();
    }
    fn oneClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        of(ctx.?).replaceOne();
    }
    fn everyClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        of(ctx.?).replaceEvery();
    }
    fn actionsClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self = of(ctx.?);
        self.endField();
        self.keysBack();
        self.allActions();
    }
    fn previousClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        of(ctx.?).findNext(.backward);
    }
    fn nextClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        of(ctx.?).findNext(.forward);
    }
    fn chosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        const self = of(ctx.?);
        self.do(self.acts[i]);
    }

    fn answered(ctx: ?*anyopaque, _: *zui.Ui, button: usize) void {
        const self = of(ctx.?);
        const what = self.asking;
        self.asking = .nothing;
        switch (what) {
            .nothing, .told => {},
            .refused => self.quit = true,
            .close => switch (button) {
                0 => {
                    self.closes = true;
                    self.save(false);
                },
                1 => {
                    self.file.forget();
                    self.quit = true;
                },
                else => {},
            },
            .theirs => {
                if (button == 0) return self.save(true);
                self.closes = false;
                if (button == 1) self.reload();
            },
            .replace => {
                if (button == 0) return self.save(true);
                self.closes = false;
                self.dropTarget();
            },
            .restore => {
                switch (button) {
                    0 => {
                        self.file.restore();
                        self.area.reset();
                        self.say("Restored. It is not saved yet.", .{});
                    },
                    1 => self.file.discard(),
                    else => {
                        self.file.leave();
                        self.say("It is kept, and offered again the next time.", .{});
                    },
                }
                self.relabel();
            },
        }
    }

    fn closing(ctx: *anyopaque) void {
        of(ctx).close();
    }

    fn closeState(ctx: *anyopaque) client.CloseState {
        const self = of(ctx);
        if (self.quit) return .going;
        // A new text that is to be saved first waits for its name.
        const naming = self.closes and self.asks_for == .place;
        return if (self.ui.n_overlays > 0 or naming) .asking else .kept;
    }

    fn focus(ctx: *anyopaque, on: bool) void {
        const self = of(ctx);
        self.area.active = on;
        self.area.refresh();
        if (on and self.file.look()) self.relabel();
    }

    fn key(ctx: *anyopaque, k: zui.event.Key) bool {
        const self = of(ctx);
        if (self.ui.n_overlays > 0 or k.mods.super) return false;
        const letter: u8 = if (k.sym < 128) std.ascii.toLower(@intCast(k.sym)) else 0;
        // A click elsewhere took the keys from the field.
        if (self.asks_for != .nothing and !self.field.node.focused) self.endField();
        if (k.sym == sym.escape) {
            self.closes = false;
            if (self.finder != null or self.replacer != null) {
                self.endFind();
                self.area.moved();
                self.say("Stopped.", .{});
            } else if (self.asks_for != .nothing) self.endField() else if (self.find_open) self.closeFind();
            return true;
        }
        const f1 = 0xffbe;
        const menu_key = 0xff67;
        if (k.sym == menu_key or k.sym == f1 + 9) {
            if (k.sym == menu_key or k.mods.shift) {
                const at = self.area.cursorAt();
                menuAt(ctx, at[0], at[1]);
            } else self.allActions();
            return true;
        }
        if (k.sym == f1 + 2) {
            self.findNext(if (k.mods.shift) .backward else .forward);
            return true;
        }
        if (self.typingIn()) |f| if (self.fieldKey(f, k, letter)) return true;
        if (!k.mods.ctrl or k.mods.alt) return false;
        const keypad_plus = 0xffab;
        const keypad_minus = 0xffad;
        const act: Act = switch (letter) {
            's' => if (k.mods.shift) .save_as else .save,
            'f' => .find,
            'r', 'h' => .replace,
            'g' => .go_to,
            'n' => .another,
            'w' => .close,
            '+', '=' => .larger,
            '-' => .smaller,
            '0' => .usual,
            else => switch (k.sym) {
                keypad_plus => .larger,
                keypad_minus => .smaller,
                else => return false,
            },
        };
        self.endField();
        self.do(act);
        return true;
    }

    /// A key for the field `f`, beyond what a field does by itself.
    fn fieldKey(self: *Window, f: *w.TextField, k: zui.event.Key, letter: u8) bool {
        const insert_key = 0xff63;
        if (k.sym == insert_key and k.mods.shift) {
            self.area.want_paste = true;
            return true;
        }
        if (k.mods.ctrl and !k.mods.alt) {
            switch (letter) {
                'a' => f.selectAll(&self.ui),
                'c' => {
                    self.area.copied.clearRetainingCapacity();
                    self.area.copied.appendSlice(self.gpa, f.text()) catch return true;
                    self.area.did_copy = true;
                },
                'v' => self.area.want_paste = true,
                // These would be for the text, and it does not have the keys.
                'x', 'y', 'z' => {},
                else => return false,
            }
            return true;
        }
        if (f == &self.with and (k.sym == sym.@"return" or k.sym == sym.kp_enter)) {
            self.replaceOne();
            return true;
        }
        if (f != &self.query) return false;
        if (k.sym == sym.@"return" or k.sym == sym.kp_enter) {
            self.findNext(if (k.mods.shift) .backward else .forward);
            return true;
        }
        const before = std.hash.Wyhash.hash(0, f.text());
        self.ui.dispatch(.{ .key = k });
        if (std.hash.Wyhash.hash(0, f.text()) != before) self.find(self.find_from, .forward);
        return true;
    }
};
