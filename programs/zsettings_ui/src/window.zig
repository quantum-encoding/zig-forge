//! The window: its pages at the left, and what the open one says at the right.

const std = @import("std");
const zui = @import("zui");
const client = @import("zcomp_client");
const bars = @import("zcomp_panel").styles;
const names = @import("names");
const proc = @import("proc");
const info = @import("info.zig");
const prefs = @import("prefs.zig");
const Sheet = @import("sheet.zig").Sheet;
const Line = @import("sheet.zig").Line;
const Choice = @import("choice.zig").Choice;
const w = zui.widgets;

pub const Fault = error{ NotAllowed, DiskFull, ReadOnly, Failed };
/// A network card. What is null could not be found out.
pub const Card = struct {
    name: []const u8,
    /// It has a cable with something at its other end, or needs none.
    linked: ?bool = null,
    address: ?info.Address = null,
    mask: ?info.Address = null,
};
pub const Room = struct { total: u64, free: u64 };
/// A person's account. `own`: whose session this is.
pub const User = struct { name: []const u8, full_name: []const u8 = "", own: bool = false };

/// What the host found, each as the system has it. Empty: it could not be read.
pub const Facts = struct {
    version: []const u8 = "",
    cpuinfo: []const u8 = "",
    meminfo: []const u8 = "",
    uptime: []const u8 = "",
    mounts: []const u8 = "",
    /// The user's settings, as in their file. Empty: there is none. Null: it is there, and could not be
    /// read; nothing is written over it then.
    prefs: ?[]const u8 = "",
    /// All but the machine's own loop. Null: the system does not say.
    cards: ?[]const Card = null,
    routes: []const u8 = "",
    name_servers: []const u8 = "",
    screen: []const u8 = "",
    /// Null: the system does not say.
    users: ?[]const User = null,
    /// Whether there is a program that makes the device sounds.
    sounds: bool = true,
    /// What the machine's time zone and keyboard are called now, each as in the host's list if it is there.
    zone: []const u8 = "",
    keyboard: []const u8 = "",
    /// Seconds since 1970, and how many local time is ahead of UTC.
    unix: i64 = 0,
    ahead: i32 = 0,
};

/// What the machine has for all its users.
pub const Setting = enum { zone, keyboard };
/// What can be asked for about accounts. It takes a password, on a screen of the system's.
pub const Account = union(enum) {
    add,
    /// The user's own.
    password,
    /// By name; the home folder goes with it.
    remove: []const u8,
};
pub const Answer = union(enum) {
    done,
    /// By whoever was asked for the password.
    refused,
    failed,
    /// For so many seconds at the most.
    busy: u32,
    no_password,
    /// The account that is to go has somebody in it, or a program that runs.
    in_use,
    /// Something is mounted in its home folder.
    mounted,
    /// A rule about who may run what names it.
    in_rules,
    unavailable,
};

pub const Host = struct {
    ctx: *anyopaque,
    /// What there is to choose from.
    zones: []const []const u8 = &.{},
    keyboards: []const []const u8 = &.{},
    vt: *const VTable,

    pub const VTable = struct {
        /// What it finds is allocated with `a`, which lasts until the next look.
        look: *const fn (*anyopaque, a: std.mem.Allocator) Facts,
        /// Of the disk that has this folder.
        room: *const fn (*anyopaque, folder: []const u8) ?Room,
        /// Put `text` in the place of the user's settings, whole or not at all.
        save: *const fn (*anyopaque, text: []const u8) Fault!void,
        /// Ask for the setting at `i` of its list. `answered` is called with what became of it, once.
        ask: *const fn (*anyopaque, what: Setting, i: usize) void,
        /// The same for an account.
        account: *const fn (*anyopaque, what: Account) void,
    };
};

pub const Page = enum { time, zone, keyboard, display, appearance, sound, network, disks, users, about };
const titles = [_][]const u8{ "Date and time", "Time zone", "Keyboard", "Display", "Appearance", "Sound", "Network", "Disks", "Users", "About" };

/// What there is to choose from, as the user reads it, each in the order of its own list.
const bar_names = names_: {
    var all: [bars.all.len][]const u8 = undefined;
    for (&all, bars.all) |*n, s| n.* = s.label;
    break :names_ all;
};
const theme_names = names_: {
    var all: [zui.theme.all.len][]const u8 = undefined;
    for (&all, zui.theme.all) |*n, t| n.* = t.label;
    break :names_ all;
};

/// Milliseconds between two looks.
pub const period = 1000;

pub const Window = struct {
    ui: zui.Ui = undefined,
    allocator: std.mem.Allocator,
    host: Host,
    /// Of the last look: the facts and every text that is shown.
    seen: std.heap.ArenaAllocator,
    facts: Facts = .{},
    page: Page = .time,
    pages: w.List = .{ .items = &titles, .selected = 0 },
    title: w.Label = .{ .text = "", .size = 16 },
    sheet: Sheet = .{},
    clock: Choice = .{ .name = "Clock format", .of = &.{ "24-hour", "12-hour" } },
    scale: Choice = .{ .name = "Scale", .of = &.{ "Automatic", "100%", "200%", "300%" } },
    sounds: Choice = .{ .name = "Device sounds", .of = &.{ "On", "Off" } },
    bar: Choice = .{ .name = "Bar", .of = &bar_names },
    theme: Choice = .{ .name = "Style", .of = &theme_names },
    body: w.Box = .{ .padding = 12, .spacing = 10 },
    body_kids: [4]zui.Widget = undefined,
    heights: [4]zui.layout.Constraint = undefined,
    picks: [2]w.List = .{ .{ .items = &.{} }, .{ .items = &.{} } },
    changes: [2]w.Button = .{ .{ .label = "Change time zone", .primary = true }, .{ .label = "Change keyboard", .primary = true } },
    /// Asked for, and no answer yet.
    asked: ?union(enum) { setting: Setting, account: std.meta.Tag(Account) } = null,
    people: w.List = .{ .items = &.{} },
    /// Who is selected, by name: the list is made anew at each look.
    wanted: [64]u8 = undefined,
    wanted_len: usize = 0,
    for_users: [3]w.Button = .{ .{ .label = "Add account" }, .{ .label = "Remove account" }, .{ .label = "Change my password" } },
    user_kids: [3]zui.Widget = undefined,
    user_row: w.Box = .{ .dir = .horizontal, .constraints = &.{ .{ .flex = 1 }, .{ .flex = 1 }, .{ .flex = 1 } } },
    sure: w.Dialog = .{ .title = "", .message = "The home folder and all files in it are deleted.", .buttons = &.{ "Cancel", "Remove" } },
    sure_title: [96]u8 = undefined,
    /// Whom it is about, whatever the list has by the time of the answer.
    going: [64]u8 = undefined,
    going_len: usize = 0,
    words: [32]u8 = undefined,
    /// The one of the open page's list that the page says is the new one.
    told: ?usize = null,
    root: w.Box = .{ .dir = .horizontal, .padding = 8, .spacing = 8 },
    kids: [2]zui.Widget = undefined,
    dialog: w.Dialog = .{ .title = "", .message = "", .buttons = &.{"Close"} },
    quit: bool = false,

    /// `self` stays where it is afterwards.
    pub fn init(self: *Window, allocator: std.mem.Allocator, host: Host) !void {
        self.* = .{ .allocator = allocator, .host = host, .seen = .init(allocator) };
        self.clock.chosen = .{ .ctx = self, .f = clockChosen };
        self.scale.chosen = .{ .ctx = self, .f = scaleChosen };
        self.bar.chosen = .{ .ctx = self, .f = barChosen };
        self.theme.chosen = .{ .ctx = self, .f = themeChosen };
        self.sounds.chosen = .{ .ctx = self, .f = soundsChosen };
        self.picks[0].items = host.zones;
        self.picks[1].items = host.keyboards;
        self.changes[0].on_click = .{ .ctx = self, .f = zoneAsked };
        self.changes[1].on_click = .{ .ctx = self, .f = keyboardAsked };
        for (&self.for_users, &self.user_kids, [_]*const fn (?*anyopaque, *zui.Ui, usize) void{ addAsked, removeAsked, passwordAsked }) |*b, *k, f| {
            b.on_click = .{ .ctx = self, .f = f };
            k.* = b.widget();
        }
        self.user_row.kids = &self.user_kids;
        self.sure.on_result = .{ .ctx = self, .f = removeSure };
        self.body_kids = .{ self.title.widget(), self.sheet.widget(), self.clock.widget(), undefined };
        self.body.kids = self.body_kids[0..3];
        self.kids = .{ self.pages.widget(), self.body.widget() };
        self.root.kids = &self.kids;
        self.root.constraints = &.{ .{ .fixed = 160 }, .{ .flex = 1 } };
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.root.widget());
        // Not in the tree yet, and still to be drawn again when it changes.
        for ([_]*Choice{ &self.sounds, &self.scale, &self.bar, &self.theme }) |c| c.node.ui = &self.ui;
        for (&self.picks) |*p| p.node.ui = &self.ui;
        for (&self.changes) |*b| b.node.ui = &self.ui;
        for (&self.for_users) |*b| b.node.ui = &self.ui;
        self.people.node.ui = &self.ui;
        self.user_row.node.ui = &self.ui;
        self.look();
        self.open(.time);
        self.ui.setFocus(self.pages.widget());
    }

    pub fn deinit(self: *Window) void {
        self.ui.deinit();
        self.seen.deinit();
    }

    pub fn options(self: *Window) client.Options {
        return .{ .title = "Settings", .name = "settings", .width = 680, .height = 440, .min_width = 480, .min_height = 300, .on_close = closing, .ctx = self };
    }

    pub fn open(self: *Window, page: Page) void {
        self.page = page;
        self.pages.select(&self.ui, @backingInt(page));
        self.title.setText(titles[@backingInt(page)]);
        self.body.kids = switch (page) {
            .time => self.with(self.clock.widget()),
            .zone => self.choosing(.zone),
            .keyboard => self.choosing(.keyboard),
            .display => self.with(self.scale.widget()),
            .appearance => blk: {
                self.body_kids[2..4].* = .{ self.bar.widget(), self.theme.widget() };
                break :blk &self.body_kids;
            },
            .sound => if (self.facts.sounds) self.with(self.sounds.widget()) else self.body_kids[0..2],
            .users => blk: {
                self.body_kids[2..4].* = .{ self.people.widget(), self.user_row.widget() };
                break :blk &self.body_kids;
            },
            .network, .disks, .about => self.body_kids[0..2],
        };
        // Not with a control of another page: it would take the keys unseen.
        self.ui.setFocus(self.pages.widget());
        self.show();
        self.reveal();
    }

    fn with(self: *Window, choice: zui.Widget) []zui.Widget {
        self.body_kids[2] = choice;
        return self.body_kids[0..3];
    }

    fn choosing(self: *Window, what: Setting) []zui.Widget {
        const i = @backingInt(what);
        self.body_kids[2..4].* = .{ self.picks[i].widget(), self.changes[i].widget() };
        self.pick(what);
        return &self.body_kids;
    }

    /// Select what is set now, if the list has it.
    fn pick(self: *Window, what: Setting) void {
        const p = &self.picks[@backingInt(what)];
        p.selected = null;
        p.top = 0;
        for (p.items, 0..) |name, i| if (std.mem.eql(u8, name, self.current(what))) {
            p.selected = i;
        };
        p.node.invalidate();
    }

    /// Scroll to what is selected, once the list has its place.
    fn reveal(self: *Window) void {
        const p = &self.picks[@backingInt(self.setting() orelse return)];
        if (p.selected) |i| p.select(&self.ui, i);
    }

    /// Which one the open page is about.
    fn setting(self: *const Window) ?Setting {
        return switch (self.page) {
            .zone => .zone,
            .keyboard => .keyboard,
            else => null,
        };
    }

    fn current(self: *const Window, what: Setting) []const u8 {
        return switch (what) {
            .zone => self.facts.zone,
            .keyboard => self.facts.keyboard,
        };
    }

    /// Open the page that is selected at the left. After every event; true: there is more to draw.
    pub fn turn(self: *Window) bool {
        const at = self.pages.selected orelse 0;
        if (at == @backingInt(self.page)) {
            if (self.page == .users) self.want();
            const what = self.setting() orelse return false;
            if (self.told == self.picks[@backingInt(what)].selected) return false;
            self.show();
            return true;
        }
        self.open(@fromBackingInt(@intCast(at)));
        return true;
    }

    /// Look again; every `period`.
    pub fn tick(self: *Window) void {
        self.look();
        self.show();
    }

    fn look(self: *Window) void {
        var fresh: std.heap.ArenaAllocator = .init(self.allocator);
        // By the list that is shown.
        self.want();
        self.facts = self.host.vt.look(self.host.ctx, fresh.allocator());
        // They are in what goes now.
        self.sheet.lines = &.{};
        self.list(fresh.allocator()) catch {
            self.people.items = &.{};
            self.people.selected = null;
        };
        self.seen.deinit();
        self.seen = fresh;
        self.clock.set(@backingInt(prefs.clock(self.facts.prefs orelse "")));
        self.scale.set(prefs.scale(self.facts.prefs orelse "") orelse 0);
        const text = self.facts.prefs orelse "";
        self.bar.set(std.mem.indexOfScalar(*const bars.Style, &bars.all, bars.named(prefs.word(text, .bar))).?);
        const theme = zui.theme.named(prefs.word(text, .theme)) orelse zui.theme.default;
        self.theme.set(theme - &zui.theme.all[0]);
        self.sounds.set(@intFromBool(!prefs.plugSounds(self.facts.prefs orelse "")));
    }

    fn show(self: *Window) void {
        var lines: std.ArrayList(Line) = .empty;
        // Without memory for all of it the page has less, until the next look.
        (switch (self.page) {
            .time => self.timePage(&lines),
            .zone => self.zonePage(&lines),
            .keyboard => self.settingLine(&lines, .keyboard),
            .display => self.displayPage(&lines),
            .appearance => {},
            .sound => if (!self.facts.sounds) self.put(&lines, "Device sounds", "Not installed", .{}),
            .network => self.networkPage(&lines),
            .disks => self.disksPage(&lines),
            .users => if (self.facts.users == null) self.put(&lines, "Users", "Unavailable", .{}),
            .about => self.aboutPage(&lines),
        }) catch {};
        self.sheet.set(lines.items);
        // The list has what the others leave, in a window of any height.
        self.body.constraints = &.{};
        if (self.setting() != null or self.page == .users) {
            for (self.body.kids, &self.heights) |k, *h| h.* = .{ .fixed = k.measure(&self.ui).h };
            self.heights[2] = .{ .flex = 1 };
            self.body.constraints = &self.heights;
        }
        self.ui.relayout();
    }

    fn put(self: *Window, lines: *std.ArrayList(Line), name: []const u8, comptime fmt: []const u8, args: anytype) !void {
        const a = self.seen.allocator();
        try lines.append(a, .{ .name = name, .value = try std.fmt.allocPrint(a, fmt, args) });
    }

    fn timePage(self: *Window, lines: *std.ArrayList(Line)) !void {
        const f = self.facts;
        const local: u64 = @intCast(@max(0, f.unix +| f.ahead));
        const day = (std.time.epoch.EpochSeconds{ .secs = local }).getEpochDay().calculateYearDay();
        const month = day.calculateMonthDay();
        const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
        try self.put(lines, "Date", "{d} {s} {d}", .{ month.day_index + 1, months[month.month.numeric() - 1], day.year });
        var b: [8]u8 = undefined;
        try self.put(lines, "Time", "{s}", .{prefs.time(&b, prefs.clock(f.prefs orelse ""), @intCast(local % 86400))});
        const minutes = @abs(f.ahead) / 60;
        if (minutes == 0) try self.put(lines, "Time zone", "UTC", .{}) else try self.put(lines, "Time zone", "UTC{c}{d:0>2}:{d:0>2}", .{ @as(u8, if (f.ahead < 0) '-' else '+'), minutes / 60, minutes % 60 });
    }

    fn settingLine(self: *Window, lines: *std.ArrayList(Line), what: Setting) !void {
        var safe: [names.max_shown]u8 = undefined;
        const now = self.current(what);
        try self.put(lines, "Current", "{s}", .{if (now.len == 0) "Unavailable" else names.safe(&safe, now)});
        const p = self.picks[@backingInt(what)];
        self.told = p.selected;
        const new = if (p.selected) |i| p.items[i] else now;
        try self.put(lines, "New", "{s}", .{if (std.mem.eql(u8, new, now)) "Not selected" else new});
    }

    fn zonePage(self: *Window, lines: *std.ArrayList(Line)) !void {
        try self.settingLine(lines, .zone);
        try self.put(lines, "Open programs", "Change at next login", .{});
    }

    fn displayPage(self: *Window, lines: *std.ArrayList(Line)) !void {
        try self.put(lines, "Current scale", "{d}%", .{@as(u32, self.ui.scale) * 100});
        try self.put(lines, "Changes apply", "At next login", .{});
        const wanted = prefs.scale(self.facts.prefs orelse "") orelse return;
        const size = info.screen(self.facts.screen) orelse return;
        const fits = prefs.fitting(wanted, size.width, size.height);
        if (fits == wanted) return;
        const name = try std.fmt.allocPrint(self.seen.allocator(), "{d}%", .{@as(u32, wanted) * 100});
        try self.put(lines, name, "Too large for this display, {d}% is used", .{@as(u32, fits) * 100});
    }

    fn networkPage(self: *Window, lines: *std.ArrayList(Line)) !void {
        const f = self.facts;
        for (f.cards orelse &.{}) |c| {
            var safe: [names.max_shown]u8 = undefined;
            const name = try self.seen.allocator().dupe(u8, names.safe(&safe, c.name));
            // An address stays when the cable goes, and is of no use then.
            if (c.linked == false) {
                try self.put(lines, name, "Not connected", .{});
            } else if (c.address) |a| {
                const bits = if (c.mask) |m| info.prefix(m) else null;
                if (bits) |n| try self.put(lines, name, "{d}.{d}.{d}.{d}/{d}", .{ a[0], a[1], a[2], a[3], n }) else try self.put(lines, name, "{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] });
            } else try self.put(lines, name, "{s}", .{@as([]const u8, if (c.linked == null) "Unavailable" else "No address")});
        }
        if (f.cards) |all| {
            if (all.len == 0) try self.put(lines, "Network card", "None", .{});
        } else try self.put(lines, "Network cards", "Unavailable", .{});
        if (info.gateway(f.routes)) |a| try self.put(lines, "Gateway", "{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] });
        var safe: [names.max_shown]u8 = undefined;
        if (info.nameServer(f.name_servers)) |s| try self.put(lines, "DNS server", "{s}", .{names.safe(&safe, s)});
    }

    fn disksPage(self: *Window, lines: *std.ArrayList(Line)) !void {
        const a = self.seen.allocator();
        var it: info.Mounts = .{ .text = self.facts.mounts };
        var folder: [4096]u8 = undefined;
        while (it.next(&folder)) |m| {
            const room = self.host.vt.room(self.host.ctx, m.folder) orelse continue;
            if (room.total == 0) continue;
            const free = @min(room.free, room.total);
            var safe: [names.max_shown]u8 = undefined;
            var kind: [names.max_shown]u8 = undefined;
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            try lines.append(a, .{
                .name = try a.dupe(u8, names.safe(&safe, m.folder)),
                .value = try std.fmt.allocPrint(a, "{s} free of {s}, {s}", .{ proc.bytes(&b1, free), proc.bytes(&b2, room.total), names.safe(&kind, m.kind) }),
                .share = @intCast(@as(u128, room.total - free) * 1000 / room.total),
            });
        }
    }

    fn aboutPage(self: *Window, lines: *std.ArrayList(Line)) !void {
        const f = self.facts;
        if (info.version(f.version)) |v| {
            try self.put(lines, "Zigix version", "{s}", .{v.number});
            try self.put(lines, "Architecture", "{s}", .{v.machine});
        }
        const p = info.processors(f.cpuinfo);
        var safe: [names.max_shown]u8 = undefined;
        if (p.model) |m| try self.put(lines, "Processor", "{s}", .{names.safe(&safe, m)});
        if (p.count > 0) try self.put(lines, "CPUs", "{d}", .{p.count});
        var b: [32]u8 = undefined;
        if (proc.memory(f.meminfo)) |m| try self.put(lines, "Memory", "{s}", .{proc.bytes(&b, m.total)});
        if (proc.uptime(f.uptime)) |s| {
            const days = s / 86400;
            const hours = s / 3600 % 24;
            const minutes = s / 60 % 60;
            if (days > 0) try self.put(lines, "Uptime", "{d} d {d} h", .{ days, hours }) else if (hours > 0) try self.put(lines, "Uptime", "{d} h {d} min", .{ hours, minutes }) else try self.put(lines, "Uptime", "{d} min", .{minutes});
        }
    }

    fn clockChosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        of(ctx.?).change(.clock, if (i == 0) "24h" else "12h");
    }
    fn scaleChosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        of(ctx.?).change(.@"display-scale", ([_][]const u8{ "auto", "1", "2", "3" })[i]);
    }
    fn barChosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        of(ctx.?).change(.bar, bars.all[i].name);
    }
    fn themeChosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        of(ctx.?).change(.theme, zui.theme.all[i].name);
    }
    fn soundsChosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        of(ctx.?).change(.@"plug-sounds", if (i == 0) "yes" else "no");
    }

    fn zoneAsked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        of(ctx.?).ask(.zone);
    }
    fn keyboardAsked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        of(ctx.?).ask(.keyboard);
    }

    fn ask(self: *Window, what: Setting) void {
        if (self.asked != null) return;
        const p = &self.picks[@backingInt(what)];
        const i = p.selected orelse return;
        if (std.mem.eql(u8, p.items[i], self.current(what))) return;
        self.asked = .{ .setting = what };
        self.host.vt.ask(self.host.ctx, what, i);
    }

    /// Remember who is selected.
    fn want(self: *Window) void {
        const all = self.facts.users orelse return;
        const i = self.people.selected orelse return;
        // The list is as the facts have it.
        if (i >= all.len or all[i].name.len > self.wanted.len) return;
        @memcpy(self.wanted[0..all[i].name.len], all[i].name);
        self.wanted_len = all[i].name.len;
    }

    fn list(self: *Window, a: std.mem.Allocator) !void {
        const all = self.facts.users orelse &.{};
        const items = try a.alloc([]const u8, all.len);
        var at: ?usize = null;
        for (all, items, 0..) |u, *item, i| {
            var b1: [names.max_shown]u8 = undefined;
            var b2: [names.max_shown]u8 = undefined;
            const more = names.safe(&b2, u.full_name);
            item.* = try std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{ names.safe(&b1, u.name), if (more.len == 0) "" else "  ", more, if (u.own) "  (signed in)" else "" });
            if (std.mem.eql(u8, u.name, self.wanted[0..self.wanted_len]) or at == null and self.wanted_len == 0 and u.own) at = i;
        }
        self.people.items = items;
        self.people.selected = at;
        self.people.top = @min(self.people.top, all.len -| 1);
        self.people.node.invalidate();
    }

    fn addAsked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        of(ctx.?).askAccount(.add);
    }
    fn passwordAsked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        of(ctx.?).askAccount(.password);
    }
    /// It asks first; so does the system, with the password.
    fn removeAsked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self = of(ctx.?);
        if (self.asked != null) return;
        const u = (self.facts.users orelse return)[self.people.selected orelse return];
        if (u.own) return self.tell("Account not removed", "You are signed in to this account.");
        if (u.name.len > self.going.len) return;
        @memcpy(self.going[0..u.name.len], u.name);
        self.going_len = u.name.len;
        var b: [names.max_shown]u8 = undefined;
        self.sure.title = std.fmt.bufPrint(&self.sure_title, "Remove {s}?", .{names.safe(&b, u.name)}) catch "Remove this account?";
        self.sure.open(&self.ui);
    }
    fn removeSure(ctx: ?*anyopaque, _: *zui.Ui, button: usize) void {
        const self = of(ctx.?);
        if (button == 1) self.askAccount(.{ .remove = self.going[0..self.going_len] });
    }

    fn askAccount(self: *Window, what: Account) void {
        if (self.asked != null) return;
        self.asked = .{ .account = std.meta.activeTag(what) };
        self.host.vt.account(self.host.ctx, what);
    }

    fn tell(self: *Window, title: []const u8, message: []const u8) void {
        self.dialog.title = title;
        self.dialog.message = message;
        self.dialog.open(&self.ui);
    }

    /// What became of the change that was asked for.
    pub fn answered(self: *Window, a: Answer) void {
        const what = self.asked orelse return;
        self.asked = null;
        self.tick();
        // After a no the one that was wanted stays selected.
        if (a == .done) switch (what) {
            .setting => |x| {
                self.pick(x);
                self.show();
                self.reveal();
            },
            // It can be seen in the list.
            .account => |x| if (x == .password) return self.tell("Password changed", "It counts from the next login on."),
        };
        self.dialog.title = switch (what) {
            .setting => |x| switch (x) {
                .zone => "Time zone not changed",
                .keyboard => "Keyboard not changed",
            },
            .account => |x| switch (x) {
                .add => "Account not created",
                .password => "Password not changed",
                .remove => "Account not removed",
            },
        };
        self.dialog.message = switch (a) {
            // Whoever said no knows it.
            .done, .refused => return,
            .failed => "The change could not be saved.",
            .busy => |s| std.fmt.bufPrint(&self.words, "Retry in {d} s.", .{s}) catch unreachable,
            .no_password => "No administrator password is set.",
            .in_use => "It is signed in, or one of its programs runs.",
            .mounted => "Something is mounted in its home folder.",
            .in_rules => "A rule for running commands names it.",
            .unavailable => "The settings service is not running.",
        };
        self.dialog.open(&self.ui);
    }

    fn change(self: *Window, name: prefs.Name, value: []const u8) void {
        // By the file as it is now, not as it was at the last look.
        self.look();
        self.keep(name, value) catch |e| self.unsaved(e);
        self.tick();
    }

    fn keep(self: *Window, name: prefs.Name, value: []const u8) (Fault || error{Unread})!void {
        const old = self.facts.prefs orelse return error.Unread;
        const text = prefs.with(self.seen.allocator(), old, name, value) catch return error.Failed;
        // It could not be read again.
        if (text.len > prefs.max) return error.Failed;
        try self.host.vt.save(self.host.ctx, text);
    }

    fn unsaved(self: *Window, e: (Fault || error{Unread})) void {
        self.dialog.title = "Settings not saved";
        self.dialog.message = switch (e) {
            error.NotAllowed => "Permission denied.",
            error.DiskFull => "The disk is full.",
            error.ReadOnly => "The disk is read-only.",
            error.Failed => "The settings file could not be written.",
            error.Unread => "The settings file could not be read.",
        };
        self.dialog.open(&self.ui);
    }

    fn of(ctx: *anyopaque) *Window {
        return @ptrCast(@alignCast(ctx));
    }
    fn closing(ctx: *anyopaque) void {
        of(ctx).quit = true;
    }
};
