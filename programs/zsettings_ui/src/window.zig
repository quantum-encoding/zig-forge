//! The window: its pages at the left, and what the open one says at the right.

const std = @import("std");
const zui = @import("zui");
const client = @import("zcomp_client");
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
    /// Whether there is a program that makes the device sounds.
    sounds: bool = true,
    /// Seconds since 1970, and how many local time is ahead of UTC.
    unix: i64 = 0,
    ahead: i32 = 0,
};

pub const Host = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        /// What it finds is allocated with `a`, which lasts until the next look.
        look: *const fn (*anyopaque, a: std.mem.Allocator) Facts,
        /// Of the disk that has this folder.
        room: *const fn (*anyopaque, folder: []const u8) ?Room,
        /// Put `text` in the place of the user's settings, whole or not at all.
        save: *const fn (*anyopaque, text: []const u8) Fault!void,
    };
};

pub const Page = enum { time, display, sound, network, disks, about };
const titles = [_][]const u8{ "Date and time", "Display", "Sound", "Network", "Disks", "About" };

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
    body: w.Box = .{ .padding = 12, .spacing = 10 },
    body_kids: [3]zui.Widget = undefined,
    root: w.Box = .{ .dir = .horizontal, .padding = 8, .spacing = 8 },
    kids: [2]zui.Widget = undefined,
    dialog: w.Dialog = .{ .title = "", .message = "", .buttons = &.{"Close"} },
    quit: bool = false,

    /// `self` stays where it is afterwards.
    pub fn init(self: *Window, allocator: std.mem.Allocator, host: Host) !void {
        self.* = .{ .allocator = allocator, .host = host, .seen = .init(allocator) };
        const theme = try zui.Theme.zinc(allocator);
        self.clock.chosen = .{ .ctx = self, .f = clockChosen };
        self.scale.chosen = .{ .ctx = self, .f = scaleChosen };
        self.sounds.chosen = .{ .ctx = self, .f = soundsChosen };
        self.body_kids = .{ self.title.widget(), self.sheet.widget(), self.clock.widget() };
        self.body.kids = &self.body_kids;
        self.kids = .{ self.pages.widget(), self.body.widget() };
        self.root.kids = &self.kids;
        self.root.constraints = &.{ .{ .fixed = 160 }, .{ .flex = 1 } };
        try self.ui.init(allocator, theme, self.root.widget());
        // Not in the tree yet, and still to be drawn again when it changes.
        self.sounds.node.ui = &self.ui;
        self.scale.node.ui = &self.ui;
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
            .display => self.with(self.scale.widget()),
            .sound => if (self.facts.sounds) self.with(self.sounds.widget()) else self.body_kids[0..2],
            .network, .disks, .about => self.body_kids[0..2],
        };
        // Not with a control of another page: it would take the keys unseen.
        self.ui.setFocus(self.pages.widget());
        self.show();
    }

    fn with(self: *Window, choice: zui.Widget) []zui.Widget {
        self.body_kids[2] = choice;
        return &self.body_kids;
    }

    /// Open the page that is selected at the left. After every event; true: there is more to draw.
    pub fn turn(self: *Window) bool {
        const at = self.pages.selected orelse 0;
        if (at == @backingInt(self.page)) return false;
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
        self.facts = self.host.vt.look(self.host.ctx, fresh.allocator());
        // They are in what goes now.
        self.sheet.lines = &.{};
        self.seen.deinit();
        self.seen = fresh;
        self.clock.set(@backingInt(prefs.clock(self.facts.prefs orelse "")));
        self.scale.set(prefs.scale(self.facts.prefs orelse "") orelse 0);
        self.sounds.set(@intFromBool(!prefs.plugSounds(self.facts.prefs orelse "")));
    }

    fn show(self: *Window) void {
        var lines: std.ArrayList(Line) = .empty;
        // Without memory for all of it the page has less, until the next look.
        (switch (self.page) {
            .time => self.timePage(&lines),
            .display => self.displayPage(&lines),
            .sound => if (!self.facts.sounds) self.put(&lines, "Device sounds", "Not installed", .{}),
            .network => self.networkPage(&lines),
            .disks => self.disksPage(&lines),
            .about => self.aboutPage(&lines),
        }) catch {};
        self.sheet.set(lines.items);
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
    fn soundsChosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        of(ctx.?).change(.@"plug-sounds", if (i == 0) "yes" else "no");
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
