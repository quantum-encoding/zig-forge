//! The window over a pretend system.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const s = @import("zsettings_ui");
const testing = std.testing;
const expect = testing.expect;
const eq = testing.expectEqualStrings;
const sym = zui.event.sym;

pub const System = struct {
    win: s.Window = undefined,
    facts: s.window.Facts = .{
        .version = "Zigix version 0.10.0 (x86_64) #1 SMP\n",
        .cpuinfo = "processor\t: 0\nmodel name\t: Example CPU 3000\n\nprocessor\t: 1\nmodel name\t: Example CPU 3000\n",
        .meminfo = "MemTotal:       16000000 kB\nMemAvailable:   12000000 kB\n",
        .uptime = "12345.67 0.00\n",
        .mounts = "/dev/sda2 / ext4 rw 0 0\nproc /proc proc rw 0 0\n/dev/sdb1 /media/old\\040disk vfat rw 0 0\n",
        .cards = &.{ .{ .name = "eth0", .linked = true, .address = .{ 192, 168, 1, 20 }, .mask = .{ 255, 255, 255, 0 } }, .{ .name = "eth1", .linked = false } },
        .routes = "Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\neth0\t00000000\t0101A8C0\t0003\t0\t0\t0\t00000000\t0\t0\t0\n",
        .name_servers = "nameserver 192.168.1.1\n",
        .zone = "Berlin, Madrid, Paris, Rome",
        .keyboard = "English (US)",
        .users = &.{ .{ .name = "anna", .full_name = "Anna Mu\u{f1}oz", .own = true }, .{ .name = "bea" } },
        // 31 December 2026, 21:05:09 UTC.
        .unix = 1798751109,
        .ahead = 3600,
    },
    file: [s.prefs.max + 256]u8 = undefined,
    len: usize = 0,
    saved: usize = 0,
    fault: ?s.window.Fault = null,
    unread: bool = false,
    /// What was asked for, and how often.
    wanted: ?struct { s.window.Setting, usize } = null,
    asks: usize = 0,
    about: ?s.window.Account = null,
    name: [64]u8 = undefined,

    const zones = [_][]const u8{ "UTC", "London, Dublin, Lisbon", "Berlin, Madrid, Paris, Rome", "Athens, Helsinki, Kyiv", "New York, Toronto", "Chicago", "Denver", "Los Angeles", "India", "China, Singapore", "Japan, Korea", "Sydney, Melbourne" };

    pub fn init(d: *System, gpa: std.mem.Allocator) !void {
        try d.win.init(gpa, .{ .ctx = d, .zones = &zones, .keyboards = &.{ "English (US)", "English (UK)", "Spanish" }, .vt = &.{ .look = look, .room = room, .save = save, .ask = ask, .account = account } });
        d.win.ui.resize(680, 440);
    }
    fn of(ctx: *anyopaque) *System {
        return @ptrCast(@alignCast(ctx));
    }
    fn look(ctx: *anyopaque, a: std.mem.Allocator) s.window.Facts {
        const d = of(ctx);
        var f = d.facts;
        // Its own copy each time, as from a file: one that is kept too long is found out.
        f.prefs = if (d.unread) null else a.dupe(u8, d.file[0..d.len]) catch null;
        f.mounts = a.dupe(u8, f.mounts) catch "";
        if (f.cards) |all| f.cards = a.dupe(s.window.Card, all) catch null;
        if (f.users) |all| {
            const own = a.dupe(s.window.User, all) catch return f;
            for (own) |*u| u.name = a.dupe(u8, u.name) catch "";
            f.users = own;
        }
        return f;
    }
    fn room(_: *anyopaque, folder: []const u8) ?s.window.Room {
        if (std.mem.eql(u8, folder, "/")) return .{ .total = 500_000_000_000, .free = 380_000_000_000 };
        if (std.mem.eql(u8, folder, "/media/old disk")) return .{ .total = 32_000_000_000, .free = 1_600_000_000 };
        return null;
    }
    fn save(ctx: *anyopaque, text: []const u8) s.window.Fault!void {
        const d = of(ctx);
        if (d.fault) |f| return f;
        @memcpy(d.file[0..text.len], text);
        d.len = text.len;
        d.saved += 1;
    }
    fn ask(ctx: *anyopaque, what: s.window.Setting, i: usize) void {
        const d = of(ctx);
        d.wanted = .{ what, i };
        d.asks += 1;
    }
    fn account(ctx: *anyopaque, what: s.window.Account) void {
        const d = of(ctx);
        d.about = what;
        // The name is the window's.
        if (what == .remove) {
            @memcpy(d.name[0..what.remove.len], what.remove);
            d.about = .{ .remove = d.name[0..what.remove.len] };
        }
        d.asks += 1;
    }
    pub fn key(d: *System, k: u32) void {
        d.win.ui.dispatch(.{ .key = .{ .sym = k, .text = if (k == sym.@"return") "\r" else "" } });
        _ = d.win.turn();
    }
    pub fn click(d: *System, x: i32, y: i32) void {
        for ([_]bool{ true, false }) |down| d.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .pressed = down } });
        _ = d.win.turn();
    }
    fn choose(d: *System, i: usize) void {
        const r = d.win.clock.place(&d.win.ui, i);
        d.click(r.x + 4, r.y + 4);
    }
    fn value(d: *System, name: []const u8) []const u8 {
        for (d.win.sheet.lines) |l| if (std.mem.eql(u8, l.name, name)) return l.value;
        return "";
    }
};

test "pages: by keys and by clicks, and what each says" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    try eq("31 December 2026", d.value("Date"));
    try eq("22:05", d.value("Time"));
    try eq("UTC+01:00", d.value("Time zone"));
    d.key(sym.down);
    try expect(d.win.page == .zone);
    try eq("Berlin, Madrid, Paris, Rome", d.value("Current"));
    d.key(sym.down);
    try expect(d.win.page == .keyboard and d.win.sheet.lines.len == 2);
    try eq("English (US)", d.value("Current"));
    d.key(sym.down);
    try expect(d.win.page == .display);
    try eq("100%", d.value("Current scale"));
    d.key(sym.down);
    try expect(d.win.page == .appearance and d.win.sheet.lines.len == 0);
    d.key(sym.down);
    try expect(d.win.page == .sound and d.win.sheet.lines.len == 0);
    d.key(sym.down);
    try expect(d.win.page == .network);
    try eq("192.168.1.20/24", d.value("eth0"));
    try eq("Not connected", d.value("eth1"));
    try eq("192.168.1.1", d.value("Gateway"));
    try eq("192.168.1.1", d.value("DNS server"));
    d.key(sym.down);
    try expect(d.win.page == .disks);
    try eq("380 GB free of 500 GB, ext4", d.value("/"));
    try eq("1.6 GB free of 32 GB, vfat", d.value("/media/old disk"));
    try expect(d.win.sheet.lines.len == 2);
    try testing.expectEqual(@as(?u16, 240), d.win.sheet.lines[0].share);
    const b = d.win.pages.node.bounds;
    d.click(b.x + 20, b.y + 10 + 9 * @as(i32, @intCast(zui.widgets.List.rowHeight(&d.win.ui))));
    try expect(d.win.page == .about);
    try eq("0.10.0", d.value("Zigix version"));
    try eq("x86_64", d.value("Architecture"));
    try eq("Example CPU 3000", d.value("Processor"));
    try eq("2", d.value("CPUs"));
    try eq("16 GB", d.value("Memory"));
    try eq("3 h 25 min", d.value("Uptime"));
    // What cannot be read is left out.
    d.facts = .{};
    d.win.tick();
    try expect(d.win.sheet.lines.len == 0);
    d.key(sym.up);
    try eq("Unavailable", d.value("Users"));
    d.key(sym.up);
    try expect(d.win.sheet.lines.len == 0);
}

test "users: who there is, and what is asked for of the system" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.win.open(.users);
    try testing.expectEqual(2, d.win.people.items.len);
    try eq("anna  Anna Mu\u{f1}oz  (signed in)", d.win.people.items[0]);
    try eq("bea", d.win.people.items[1]);
    try testing.expectEqual(0, d.win.people.selected.?);
    // By the keyboard: the list, then the three buttons.
    for ([_]u32{ sym.tab, sym.tab, sym.@"return" }) |k| d.key(k);
    try expect(d.about.? == .add and d.asks == 1);
    // One at a time.
    for ([_]u32{ sym.tab, sym.tab, sym.@"return" }) |k| d.key(k);
    try testing.expectEqual(1, d.asks);
    d.win.answered(.refused);
    try expect(!d.win.ui.isOpen(d.win.dialog.widget()));
    d.key(sym.@"return");
    try expect(d.about.? == .password and d.asks == 2);
    d.win.answered(.done);
    try eq("Password changed", d.win.dialog.title);
    d.key(sym.@"return");
    try expect(!d.win.ui.isOpen(d.win.dialog.widget()));
}

test "users: removing asks first, says what goes, and is of who was asked about" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.win.open(.users);
    const at = struct {
        fn f(x: *System, i: usize) void {
            const b = x.win.for_users[i].node.bounds;
            x.click(b.x + 5, b.y + 5);
        }
    }.f;
    // One's own: never.
    at(&d, 1);
    try eq("You are signed in to this account.", d.win.dialog.message);
    d.key(sym.@"return");
    try testing.expectEqual(0, d.asks);

    d.win.people.select(&d.win.ui, 1);
    _ = d.win.turn();
    at(&d, 1);
    try eq("Remove bea?", d.win.sure.title);
    try eq("The home folder and all files in it are deleted.", d.win.sure.message);
    // Enter is no.
    d.key(sym.@"return");
    try expect(d.asks == 0 and !d.win.ui.isOpen(d.win.sure.widget()));
    at(&d, 1);
    // Another account comes before it in the list meanwhile.
    d.facts.users = &.{ .{ .name = "anna", .own = true }, .{ .name = "ari" }, .{ .name = "bea" } };
    d.win.tick();
    for ([_]u32{ sym.tab, sym.@"return" }) |k| d.key(k);
    try testing.expectEqual(1, d.asks);
    try eq("bea", d.about.?.remove);
    try testing.expectEqual(2, d.win.people.selected.?);
    d.win.answered(.in_use);
    try eq("Account not removed", d.win.dialog.title);
    try eq("It is signed in, or one of its programs runs.", d.win.dialog.message);
    d.key(sym.@"return");
    // Gone: nobody is selected, and nobody is removed.
    d.facts.users = &.{.{ .name = "anna", .own = true }};
    d.win.tick();
    try testing.expectEqual(null, d.win.people.selected);
    at(&d, 1);
    try testing.expectEqual(1, d.asks);
    d.facts.users = null;
    d.win.tick();
    at(&d, 1);
    try testing.expectEqual(1, d.asks);
    for ([_]struct { s.window.Account, []const u8 }{ .{ .add, "Account not created" }, .{ .password, "Password not changed" } }) |c| {
        at(&d, if (c[0] == .add) 0 else 2);
        d.win.answered(.failed);
        try eq(c[1], d.win.dialog.title);
        d.key(sym.@"return");
    }
}

test "appearance: what there is, as the file has it, and each choice is its own line there" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.win.open(.appearance);
    try eq("Dock", d.win.bar.of[d.win.bar.at]);
    try eq("Dark", d.win.theme.of[d.win.theme.at]);
    // By the pointer, and by the keys.
    const taskbar = d.win.bar.place(&d.win.ui, 1);
    d.click(taskbar.x + 4, taskbar.y + 4);
    try eq("bar = taskbar\n", d.file[0..d.len]);
    for ([_]u32{ sym.tab, sym.right }) |k| d.key(k);
    try eq("bar = taskbar\ntheme = light\n", d.file[0..d.len]);
    try eq("Taskbar", d.win.bar.of[d.win.bar.at]);
    try eq("Light", d.win.theme.of[d.win.theme.at]);
    d.key(sym.left);
    try eq("bar = taskbar\ntheme = dark\n", d.file[0..d.len]);
    // One that could not be saved stays as it was.
    d.fault = error.DiskFull;
    d.key(sym.right);
    try eq("Dark", d.win.theme.of[d.win.theme.at]);
    try expect(d.win.ui.isOpen(d.win.dialog.widget()));
}

test "appearance: a file that says nothing, or nonsense, is the default, and the rest of it stays" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.win.open(.appearance);
    const noise = "bar = \xff\x00\x01\ntheme\n===\ntheme = \n\x80";
    for ([_][]const u8{ "", "bar=\ntheme=", "bar = Taskbar\ntheme = solarized", "bar taskbar\ntheme: light", "#bar = taskbar\n#theme = light", noise }) |text| {
        @memcpy(d.file[0..text.len], text);
        d.len = text.len;
        d.win.tick();
        try eq("Dock", d.win.bar.of[d.win.bar.at]);
        try eq("Dark", d.win.theme.of[d.win.theme.at]);
    }
    const mine = "clock = 12h\nbar = what # mine\n";
    @memcpy(d.file[0..mine.len], mine);
    d.len = mine.len;
    d.win.tick();
    const r = d.win.bar.place(&d.win.ui, 1);
    d.click(r.x + 4, r.y + 4);
    try eq("clock = 12h\nbar = taskbar # mine\n", d.file[0..d.len]);
    // Too long to be one of these, or not to be read: nothing is written over it.
    d.unread = true;
    d.win.tick();
    try eq("Dock", d.win.bar.of[d.win.bar.at]);
    const before = d.saved;
    d.click(r.x + 4, r.y + 4);
    try testing.expectEqual(before, d.saved);
}

test "device sounds: on unless the file says otherwise, and the clock's line stays" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.choose(1);
    d.win.open(.sound);
    // The clock's control had the keys; it is not shown any more.
    d.key(sym.left);
    try eq("clock = 12h\n", d.file[0..d.len]);
    try expect(d.win.sounds.at == 0);
    const r = d.win.sounds.place(&d.win.ui, 1);
    d.click(r.x + 4, r.y + 4);
    try eq("clock = 12h\nplug-sounds = no\n", d.file[0..d.len]);
    try expect(d.win.sounds.at == 1);
    d.key(sym.left);
    try eq("clock = 12h\nplug-sounds = yes\n", d.file[0..d.len]);
}

test "display scale: one that is too large for the display is said to be" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.facts.screen = "gpu0 firmware\nconsole 1280x800 pitch 5120 xrgb8888\n";
    d.win.open(.display);
    try expect(d.win.sheet.lines.len == 2);
    var r = d.win.scale.place(&d.win.ui, 3);
    d.click(r.x + 4, r.y + 4);
    d.win.tick();
    try eq("Too large for this display, 200% is used", d.value("300%"));
    // The control is further down by a line.
    r = d.win.scale.place(&d.win.ui, 2);
    d.click(r.x + 4, r.y + 4);
    d.win.tick();
    try expect(d.win.scale.at == 2 and d.win.sheet.lines.len == 2);
}

test "network: what is not known is said, or left out" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.facts.routes = "";
    d.facts.name_servers = "";
    d.win.tick();
    d.win.open(.network);
    try expect(d.win.sheet.lines.len == 2);
    const a: s.info.Address = .{ 10, 0, 2, 15 };
    const Case = struct { s.window.Card, []const u8 };
    for ([_]Case{
        .{ .{ .name = "a" }, "Unavailable" },
        .{ .{ .name = "a", .linked = true }, "No address" },
        .{ .{ .name = "a", .address = a }, "10.0.2.15" },
        .{ .{ .name = "a", .address = a, .mask = .{ 255, 0, 255, 0 } }, "10.0.2.15" },
        .{ .{ .name = "a", .linked = true, .address = a, .mask = .{ 255, 255, 240, 0 } }, "10.0.2.15/20" },
        .{ .{ .name = "a", .linked = false, .address = a }, "Not connected" },
    }) |c| {
        d.facts.cards = &.{c[0]};
        d.win.tick();
        try eq(c[1], d.value("a"));
    }
    d.facts.cards = null;
    d.win.tick();
    try eq("Unavailable", d.value("Network cards"));
    d.facts.cards = &.{};
    d.win.tick();
    try eq("None", d.value("Network card"));
}

test "device sounds: no control where nothing makes them" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.facts.sounds = false;
    d.win.tick();
    d.win.open(.sound);
    try eq("Not installed", d.value("Device sounds"));
    try expect(d.win.body.kids.len == 2);
}

test "display scale: in the user's file, and by the file" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.win.open(.display);
    try expect(d.win.scale.at == 0);
    for ([_]struct { usize, []const u8 }{ .{ 3, "3" }, .{ 1, "1" }, .{ 2, "2" }, .{ 0, "auto" } }) |c| {
        const r = d.win.scale.place(&d.win.ui, c[0]);
        d.click(r.x + 4, r.y + 4);
        var b: [40]u8 = undefined;
        try eq(try std.fmt.bufPrint(&b, "display-scale = {s}\n", .{c[1]}), d.file[0..d.len]);
        try expect(d.win.scale.at == c[0]);
        // All of it is on the page.
        try expect(r.right() <= d.win.body.node.bounds.right());
    }
    for ([_][]const u8{ "0", "4", "2x", "", "-1", "200%" }) |v| {
        d.len = (try std.fmt.bufPrint(&d.file, "display-scale = {s}\n", .{v})).len;
        d.win.tick();
        try expect(d.win.scale.at == 0);
    }
}

test "time: another day by the zone, west of Greenwich, and a clock that was never set" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    const Case = struct { i64, i32, []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ 1798751109, 3 * 3600, "1 January 2027", "00:05", "UTC+03:00" },
        .{ 1798751109, -(9 * 3600 + 1800), "31 December 2026", "11:35", "UTC-09:30" },
        .{ 1709164800, 0, "29 February 2024", "00:00", "UTC" },
        .{ 0, -3600, "1 January 1970", "00:00", "UTC-01:00" },
        .{ -5, 0, "1 January 1970", "00:00", "UTC" },
    }) |c| {
        d.facts.unix = c[0];
        d.facts.ahead = c[1];
        d.win.tick();
        try eq(c[2], d.value("Date"));
        try eq(c[3], d.value("Time"));
        try eq(c[4], d.value("Time zone"));
    }
}

test "the clock's format: kept in the user's file, beside what else is there, and shown at once" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.len = (try std.fmt.bufPrint(&d.file, "later = 1\n", .{})).len;
    d.choose(1);
    try eq("later = 1\nclock = 12h\n", d.file[0..d.len]);
    try eq("10:05 PM", d.value("Time"));
    try expect(d.win.clock.at == 1 and d.saved == 1);
    // What is set is not written again.
    d.choose(1);
    try expect(d.saved == 1);
    d.key(sym.left);
    try eq("later = 1\nclock = 24h\n", d.file[0..d.len]);
    d.key(sym.left);
    try expect(d.saved == 2);
    // One that could not be kept is not shown as if it were.
    for ([_]s.window.Fault{ error.DiskFull, error.ReadOnly, error.NotAllowed, error.Failed }) |f| {
        d.fault = f;
        d.choose(1);
        try expect(d.win.ui.isOpen(d.win.dialog.widget()) and d.win.clock.at == 0);
        try eq("Settings not saved", d.win.dialog.title);
        d.key(sym.@"return");
        try expect(!d.win.ui.isOpen(d.win.dialog.widget()));
    }
}

test "a settings file that could not be read, or would be too long to be read again, stays as it is" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    const old = "later = 1\nclock = 12h\n";
    d.len = (try std.fmt.bufPrint(&d.file, old, .{})).len;
    d.unread = true;
    d.win.tick();
    d.choose(1);
    try expect(d.saved == 0);
    try eq(old, d.file[0..d.len]);
    try expect(d.win.ui.isOpen(d.win.dialog.widget()));
    try eq("Settings not saved", d.win.dialog.title);
    try eq("The settings file could not be read.", d.win.dialog.message);
    d.key(sym.@"return");
    // It can be read again.
    d.unread = false;
    d.win.tick();
    d.choose(0);
    try eq("later = 1\nclock = 24h\n", d.file[0..d.len]);
    try expect(d.saved == 1);
    // As long as one can be.
    @memset(d.file[0..s.prefs.max], '#');
    d.file[s.prefs.max - 1] = '\n';
    d.len = s.prefs.max;
    d.choose(1);
    try expect(d.saved == 1 and d.len == s.prefs.max);
    try eq("The settings file could not be written.", d.win.dialog.message);
}

test "describe: the open page as it is shown, and what is set" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    const S = struct {
        var memory: [zui.elements.size]u8 align(8) = undefined;

        fn seen(ui: *const zui.Ui) !zui.elements.Reader {
            @memset(&memory, 0);
            zui.describe.window(ui, &memory);
            const r = try zui.elements.Reader.init(&memory);
            for (0..r.count) |i| _ = try r.get(@intCast(i), ui.width, ui.height);
            return r;
        }
        fn find(ui: *const zui.Ui, r: *const zui.elements.Reader, role: zui.elements.Role, name: []const u8) !?zui.elements.Element {
            for (0..r.count) |i| {
                const e = try r.get(@intCast(i), ui.width, ui.height);
                if (e.role == role and std.mem.eql(u8, e.name, name)) return e;
            }
            return null;
        }
    };
    const ui = &d.win.ui;
    ui.relayout();
    var r = try S.seen(ui);
    try eq("22:05", (try S.find(ui, &r, .row, "Time")).?.value);
    const date = (try S.find(ui, &r, .row, "Date")).?.place;
    try testing.expectEqual(date.y + date.h, (try S.find(ui, &r, .row, "Time")).?.place.y);
    const old = (try S.find(ui, &r, .tab, "12-hour")).?;
    try expect(!old.flags.chosen and (try S.find(ui, &r, .tab, "24-hour")).?.flags.chosen);
    const group = try r.get(old.parent.?, ui.width, ui.height);
    try eq("Clock format", group.name);
    // Where it says to be is where it is.
    d.click(@intCast(old.place.x + old.place.w / 2), @intCast(old.place.y + old.place.h / 2));
    r = try S.seen(ui);
    try expect((try S.find(ui, &r, .tab, "12-hour")).?.flags.chosen);
    try eq("10:05 PM", (try S.find(ui, &r, .row, "Time")).?.value);
    // Another page: nothing of the one before.
    d.win.open(.disks);
    r = try S.seen(ui);
    try eq("380 GB free of 500 GB, ext4", (try S.find(ui, &r, .row, "/")).?.value);
    try expect(try S.find(ui, &r, .tab, "12-hour") == null and try S.find(ui, &r, .row, "Time") == null);
    // Too narrow for the values: the part that is shown.
    ui.resize(480, 300);
    r = try S.seen(ui);
    const cut = (try S.find(ui, &r, .row, "/")).?;
    try expect(cut.flags.value_cut and cut.value.len > 0 and std.mem.startsWith(u8, "380 GB free of 500 GB, ext4", cut.value));
}

test "hostile: keys, clicks and odd facts at random; every picture is whole" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    var part = try zr.Surface.init(testing.allocator, 680, 440);
    defer part.deinit(testing.allocator);
    var full = try zr.Surface.init(testing.allocator, 680, 440);
    defer full.deinit(testing.allocator);
    d.win.ui.paintAll(part);
    const keys = [_]u32{ sym.up, sym.down, sym.left, sym.right, sym.tab, sym.@"return", sym.escape };
    var junk: [300]u8 = undefined;
    for (0..3000) |i| {
        switch (r.uintLessThan(u8, 5)) {
            0, 1 => d.key(keys[r.uintLessThan(usize, keys.len)]),
            2 => d.click(r.uintLessThan(u16, 680), r.uintLessThan(u16, 440)),
            3 => {
                const n = r.uintLessThan(usize, junk.len);
                for (junk[0..n]) |*c| c.* = "/dev/ \n\\0479\x1b\xff:=("[r.uintLessThan(usize, 18)];
                inline for (.{ "version", "cpuinfo", "meminfo", "uptime", "mounts", "routes", "name_servers", "screen" }) |name| if (r.boolean()) {
                    @field(d.facts, name) = junk[0..n];
                };
                d.facts.unix = r.int(i40);
                d.facts.ahead = r.intRangeAtMost(i32, -50_000, 50_000);
                d.fault = if (r.boolean()) error.DiskFull else null;
                d.unread = r.boolean();
                if (r.boolean()) d.facts.zone = junk[0..n];
                if (r.boolean()) d.facts.keyboard = System.zones[r.uintLessThan(usize, 3)];
                d.win.tick();
                if (r.boolean()) d.win.answered(switch (r.uintLessThan(u8, 6)) {
                    0 => .done,
                    1 => .refused,
                    2 => .failed,
                    3 => .{ .busy = r.int(u32) },
                    4 => .no_password,
                    else => .unavailable,
                });
            },
            else => d.win.tick(),
        }
        _ = d.win.ui.paint(part);
        if (i % 10 == 0) {
            d.win.ui.paintAll(full);
            errdefer std.debug.print("walk: step {d}, page {t}, dialog {}\n", .{ i, d.win.page, d.win.ui.n_overlays });
            if (!part.eql(full)) for (0..440) |y| for (0..680) |x| if (part.row(@intCast(y))[x] != full.row(@intCast(y))[x]) {
                std.debug.print("differs at {d},{d}: {x} {x}, focused {}, at {d}, bounds {any}\n", .{ x, y, part.row(@intCast(y))[x], full.row(@intCast(y))[x], d.win.sounds.node.focused, d.win.sounds.at, d.win.sounds.node.bounds });
                return error.TestUnexpectedResult;
            };
        }
    }
    try expect(d.saved > 3 and d.asks > 3);
}

test "time zone and keyboard: asked for once by the button, never by the list, and shown as the machine has them" {
    for ([_]s.window.Setting{ .zone, .keyboard }) |what| {
        var d: System = .{};
        try d.init(testing.allocator);
        defer d.win.deinit();
        d.win.open(if (what == .zone) .zone else .keyboard);
        const list = &d.win.picks[@backingInt(what)];
        const old = list.selected.?;
        try expect(list.top == 0);
        try eq(d.value("Current"), list.items[old]);
        try eq("Not selected", d.value("New"));
        // What is set is not asked for.
        d.key(sym.tab);
        d.key(sym.tab);
        d.key(sym.@"return");
        try expect(d.asks == 0);
        d.click(list.node.bounds.x + 20, list.node.bounds.y + 6);
        d.key(sym.down);
        d.key(sym.@"return");
        try expect(d.asks == 0 and list.selected == 1);
        try eq(list.items[1], d.value("New"));
        const b = d.win.changes[@backingInt(what)].node.bounds;
        d.click(b.x + 20, b.y + 6);
        try expect(d.wanted.?[0] == what and d.wanted.?[1] == 1);
        d.click(b.x + 20, b.y + 6);
        try expect(d.asks == 1);
        d.win.tick();
        try expect(list.selected == 1);
        // A no: it stays selected, and can be asked for again.
        d.win.answered(.refused);
        try expect(list.selected == 1 and !d.win.ui.isOpen(d.win.dialog.widget()));
        d.click(b.x + 20, b.y + 6);
        try expect(d.asks == 2);
        if (what == .zone) d.facts.zone = list.items[1] else d.facts.keyboard = list.items[1];
        d.win.answered(.done);
        try eq(list.items[1], d.value("Current"));
        try eq("Not selected", d.value("New"));
        try expect(list.selected == 1 and !d.win.ui.isOpen(d.win.dialog.widget()));
        // An answer to nothing.
        d.win.answered(.failed);
        try expect(!d.win.ui.isOpen(d.win.dialog.widget()));
    }
}

test "time zone and keyboard: why there was no change" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    const Case = struct { s.window.Answer, []const u8 };
    for ([_]Case{
        .{ .failed, "The change could not be saved." },
        .{ .{ .busy = 27 }, "Retry in 27 s." },
        .{ .{ .busy = std.math.maxInt(u32) }, "Retry in 4294967295 s." },
        .{ .no_password, "No administrator password is set." },
        .{ .unavailable, "The settings service is not running." },
    }) |c| for ([_]s.window.Page{ .zone, .keyboard }, [_][]const u8{ "Time zone not changed", "Keyboard not changed" }) |page, title| {
        d.win.open(page);
        d.win.ui.setFocus(d.win.picks[@backingInt(page) - 1].widget());
        d.key(sym.end);
        d.key(sym.tab);
        d.key(sym.@"return");
        d.win.answered(c[0]);
        try expect(d.win.ui.isOpen(d.win.dialog.widget()));
        try eq(title, d.win.dialog.title);
        try eq(c[1], d.win.dialog.message);
        d.key(sym.@"return");
    };
}

test "time zone and keyboard: one that is in no list, or not known, is no other; the button stays in a low window" {
    var d: System = .{};
    try d.init(testing.allocator);
    defer d.win.deinit();
    d.facts.zone = "<+0545>-5:45";
    d.facts.keyboard = "";
    d.win.tick();
    d.win.open(.zone);
    try eq("<+0545>-5:45", d.value("Current"));
    try expect(d.win.picks[0].selected == null);
    d.win.ui.setFocus(d.win.changes[0].widget());
    d.key(sym.@"return");
    try expect(d.asks == 0);
    d.win.ui.resize(480, 300);
    try expect(d.win.changes[0].node.bounds.bottom() <= d.win.body.node.bounds.bottom() - 12);
    try expect(d.win.picks[0].node.bounds.bottom() < d.win.changes[0].node.bounds.y);
    // The last of a list that is longer than its place is in sight.
    d.facts.zone = System.zones[11];
    d.win.tick();
    d.win.open(.zone);
    const list = &d.win.picks[0];
    const rows = @divTrunc(list.node.bounds.h, @as(i32, @intCast(zui.widgets.List.rowHeight(&d.win.ui))));
    try expect(list.selected == 11 and rows < 12 and list.top == 12 - @as(usize, @intCast(rows)));
    d.win.open(.keyboard);
    try eq("Unavailable", d.value("Current"));
}
