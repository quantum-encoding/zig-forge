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
        // 31 December 2026, 21:05:09 UTC.
        .unix = 1798751109,
        .ahead = 3600,
    },
    file: [s.prefs.max + 256]u8 = undefined,
    len: usize = 0,
    saved: usize = 0,
    fault: ?s.window.Fault = null,
    unread: bool = false,

    pub fn init(d: *System, gpa: std.mem.Allocator) !void {
        try d.win.init(gpa, .{ .ctx = d, .vt = &.{ .look = look, .room = room, .save = save } });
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
    try expect(d.win.page == .sound and d.win.sheet.lines.len == 0);
    d.key(sym.down);
    try expect(d.win.page == .disks);
    try eq("380 GB free of 500 GB, ext4", d.value("/"));
    try eq("1.6 GB free of 32 GB, vfat", d.value("/media/old disk"));
    try expect(d.win.sheet.lines.len == 2);
    try testing.expectEqual(@as(?u16, 240), d.win.sheet.lines[0].share);
    const b = d.win.pages.node.bounds;
    d.click(b.x + 20, b.y + 10 + 3 * @as(i32, @intCast(zui.widgets.List.rowHeight(&d.win.ui))));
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
    try expect(d.win.sheet.lines.len == 0);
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
    for (0..600) |i| {
        switch (r.uintLessThan(u8, 5)) {
            0, 1 => d.key(keys[r.uintLessThan(usize, keys.len)]),
            2 => d.click(r.uintLessThan(u16, 680), r.uintLessThan(u16, 440)),
            3 => {
                const n = r.uintLessThan(usize, junk.len);
                for (junk[0..n]) |*c| c.* = "/dev/ \n\\0479\x1b\xff:=("[r.uintLessThan(usize, 18)];
                inline for (.{ "version", "cpuinfo", "meminfo", "uptime", "mounts" }) |name| if (r.boolean()) {
                    @field(d.facts, name) = junk[0..n];
                };
                d.facts.unix = r.int(i40);
                d.facts.ahead = r.intRangeAtMost(i32, -50_000, 50_000);
                d.fault = if (r.boolean()) error.DiskFull else null;
                d.unread = r.boolean();
                d.win.tick();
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
    try expect(d.saved > 0);
}
