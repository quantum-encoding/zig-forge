//! The window over a pretend system.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const m = @import("zmonitor_ui");
const Window = m.Window;
const Fault = m.window.Fault;
const patience = m.window.patience;
const Process = m.sample.Process;
const testing = std.testing;
const expect = testing.expect;
const eq = testing.expectEqualStrings;
const sym = zui.event.sym;

pub const System = struct {
    win: Window = undefined,
    list: []const Process,
    cpu: ?m.proc.Cpu = null,
    /// What was sent, as "pid" or "pid!".
    sent: [64]u8 = undefined,
    len: usize = 0,
    fault: ?Fault = null,
    /// How many of each: processors, disks and cards, with counts that jump about.
    devices: usize = 0,
    /// Or these processors, and no more.
    cores: []const m.sample.Core = &.{},
    /// Or one disk and one card of this name.
    device: []const u8 = "",
    at: u64 = 1,
    x: std.Random.DefaultPrng = .init(1),

    pub fn init(s: *System, gpa: std.mem.Allocator, uid: u32, list: []const Process, cpu: ?m.proc.Cpu) !void {
        s.* = .{ .list = list, .cpu = cpu };
        try s.win.init(gpa, .{ .ctx = s, .vt = &.{ .look = look, .end = end }, .uid = uid });
        s.win.ui.resize(720, 480);
        s.win.open(.programs);
    }
    fn look(ctx: *anyopaque, out: *m.sample.Sample) void {
        const s: *System = @ptrCast(@alignCast(ctx));
        for (s.list) |p| out.add(p) catch return;
        out.cpu = s.cpu;
        out.cpus = 4;
        out.memory = .{ .total = 4 << 30, .free = 3 << 30 };
        out.disk = .{ .total = 2_000_000_000, .free = 150_000_000 };
        out.uptime = 3 * 3600 + 25 * 60;
        if (s.cores.len > 0) {
            out.at = s.at;
            out.vitals_at = s.at;
            out.cores = out.arena.allocator().dupe(m.sample.Core, s.cores) catch return;
        }
        if (s.device.len > 0) {
            out.at = s.at;
            out.vitals_at = s.at;
            const b = out.arena.allocator();
            out.disks = b.dupe(m.proc.Disk, &.{.{ .name = s.device, .reads = 1, .read = 1, .writes = 1, .written = 1, .busy = 1 }}) catch return;
            out.cards = b.dupe(m.proc.Card, &.{.{ .name = s.device, .received = 1, .frames_in = 1, .sent = 1, .frames_out = 1, .errors = 0, .dropped = 0 }}) catch return;
        }
        if (s.devices == 0) return;
        const a = out.arena.allocator();
        const r = s.x.random();
        out.at = s.at;
        out.vitals_at = s.at;
        out.cores = a.alloc(m.sample.Core, s.devices * s.devices) catch return;
        for (out.cores) |*c| c.* = .{ .cpu = .{ .busy = r.int(u16), .all = r.int(u32) }, .lock_wait = r.int(u32), .celsius = r.int(u7), .kilohertz = if (r.boolean()) r.int(u64) else null };
        const disks = a.alloc(m.proc.Disk, s.devices) catch return;
        for (disks, 0..) |*d, i| d.* = .{ .name = ([_][]const u8{ "sda", "\x1b[31m", "nvme0n1", "vda" })[i], .reads = r.int(u64), .read = r.int(u64), .writes = r.int(u16), .written = r.int(u40), .busy = r.int(u20) };
        out.disks = disks;
        const cards = a.alloc(m.proc.Card, s.devices) catch return;
        for (cards, 0..) |*d, i| d.* = .{ .name = ([_][]const u8{ "eth0", "", "eth1", "wlan0" })[i], .received = r.int(u64), .frames_in = r.int(u64), .sent = r.int(u16), .frames_out = r.int(u40), .errors = r.int(u64), .dropped = 1 };
        out.cards = cards;
    }
    fn end(ctx: *anyopaque, pid: u32, started: u64, force: bool) Fault!void {
        const s: *System = @ptrCast(@alignCast(ctx));
        const there = for (s.list) |p| {
            if (p.pid == pid and p.started == started) break true;
        } else false;
        if (!there) return error.Gone;
        if (s.fault) |f| return f;
        const text = std.fmt.bufPrint(s.sent[s.len..], "{d}{s} ", .{ pid, if (force) "!" else "" }) catch return;
        s.len += text.len;
    }
    pub fn key(s: *System, k: u32) void {
        const e: zui.event.Key = .{ .sym = k, .text = if (k == sym.@"return") "\r" else "" };
        const o = s.win.options();
        if (!o.on_key.?(o.ctx, e)) s.win.ui.dispatch(.{ .key = e });
    }
    pub fn click(s: *System, x: i32, y: i32) void {
        for ([_]bool{ true, false }) |down| s.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .pressed = down } });
    }
    fn asks(s: *System) bool {
        return s.win.ui.isOpen(s.win.dialog.widget());
    }
    fn order(s: *System, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        for (s.win.list.rows) |p| w.print("{d} ", .{p.pid}) catch @panic("long");
        return w.buffered();
    }
};

pub const programs = [_]Process{
    .{ .pid = 1, .started = 0, .name = "zinit", .uid = 0, .owner = "root", .virtual = 900_000 },
    .{ .pid = 40, .started = 90, .name = "zsshd", .uid = 0, .owner = "root", .virtual = 2_400_000, .state = .waiting },
    .{ .pid = 55, .started = 700, .name = "zterm", .uid = 1000, .owner = "alice", .virtual = 9_000_000 },
    .{ .pid = 56, .started = 710, .name = "zsh", .uid = 1000, .owner = "alice", .virtual = 1_100_000, .state = .running, .ticks = 100 },
    .{ .pid = 60, .started = 900, .name = "a\x1b[31mb", .uid = 1000, .owner = "alice", .virtual = 700_000 },
    .{ .pid = 50, .started = 500, .name = "zcomp", .uid = 1000, .owner = "alice", .virtual = 30_000_000 },
    .{ .pid = 70, .started = 950, .name = "guess", .uid = 1001, .owner = "bob", .virtual = 5_000 },
};

test "ending one is asked, and only what is one's own is offered" {
    var s: System = undefined;
    try s.init(testing.allocator, 1000, &programs, null);
    defer s.win.deinit();
    // Nothing is selected: nothing to end.
    s.key(sym.delete);
    try expect(!s.asks());
    for (s.win.list.rows, 0..) |p, i| {
        s.win.list.select(i);
        s.key(sym.delete);
        try testing.expectEqual(p.uid == 1000, s.asks());
        if (!s.asks()) {
            try expect(std.mem.indexOf(u8, s.win.status.text, "cannot be ended") != null or std.mem.startsWith(u8, s.win.status.text, "Only "));
            continue;
        }
        try expect(std.mem.indexOfScalar(u8, s.win.dialog.message, 0x1b) == null);
        try testing.expectEqual(p.pid == 50, std.mem.indexOf(u8, s.win.dialog.message, "desktop") != null);
        // Enter and Escape leave it.
        s.key(if (i % 2 == 0) sym.@"return" else sym.escape);
        try expect(s.len == 0 and !s.asks());
    }
    s.win.list.select(0);
    try eq("a\x1b[31mb", s.win.list.current().?.name);
    s.key(sym.delete);
    s.key(sym.tab);
    s.key(sym.@"return");
    try eq("60 ", s.sent[0..s.len]);
    // Once is enough: while it is waited for, no more questions.
    s.key(sym.delete);
    try expect(!s.asks());
}

test "root may end anybody's, but not the first" {
    var s: System = undefined;
    try s.init(testing.allocator, 0, &programs, null);
    defer s.win.deinit();
    for (s.win.list.rows, 0..) |p, i| {
        s.win.list.select(i);
        const b = s.win.end.node.bounds;
        s.click(b.x + 5, b.y + 5);
        try testing.expectEqual(p.pid != 1, s.asks());
        if (s.asks()) s.key(sym.escape);
    }
}

test "one that does not end is asked about again; force is a question of its own" {
    var s: System = undefined;
    try s.init(testing.allocator, 1000, &programs, null);
    defer s.win.deinit();
    s.win.list.select(0);
    s.key(sym.delete);
    s.key(sym.tab);
    s.key(sym.@"return");
    for (1..patience) |_| s.win.tick();
    try expect(!s.asks());
    s.win.tick();
    try expect(s.asks());
    try eq("It did not end. Make it?", s.win.dialog.title);
    s.key(sym.@"return");
    try eq("60 ", s.sent[0..s.len]);
    for (0..patience + 2) |_| s.win.tick();
    try expect(!s.asks());
    // Once more, and this time it is made to.
    s.key(sym.delete);
    s.key(sym.tab);
    s.key(sym.@"return");
    for (0..patience) |_| s.win.tick();
    s.key(sym.tab);
    s.key(sym.@"return");
    try eq("60 60 60! ", s.sent[0..s.len]);
    // It went in time: no question.
    s.win.list.select(1);
    s.key(sym.delete);
    s.key(sym.tab);
    s.key(sym.@"return");
    const gone = s.win.list.current();
    try expect(gone != null);
    var left: [programs.len]Process = undefined;
    var n: usize = 0;
    for (programs) |p| if (p.pid != gone.?.pid) {
        left[n] = p;
        n += 1;
    };
    s.list = left[0..n];
    for (0..patience + 1) |_| s.win.tick();
    try expect(!s.asks() and s.win.list.selected == null);
}

test "a program has time to save before it is asked about again" {
    // In milliseconds. The other tests count in samples, whatever their number.
    try expect(@as(u64, patience) * m.window.period >= 5000);
}

test "a number that another program got is not the one that was meant" {
    var s: System = undefined;
    var list = programs;
    try s.init(testing.allocator, 1000, &list, null);
    defer s.win.deinit();
    s.win.list.select(0);
    s.key(sym.delete);
    try expect(s.asks());
    // As the question is up, it ends, and its number is another's.
    list[4].started = 5000;
    list[4].name = "precious";
    s.win.tick();
    s.key(sym.tab);
    s.key(sym.@"return");
    try expect(s.len == 0 and !s.asks() and s.win.list.selected == null);
    // What the system refuses is told.
    s.fault = error.NotAllowed;
    s.win.list.select(1);
    s.key(sym.delete);
    s.key(sym.tab);
    s.key(sym.@"return");
    try expect(s.asks());
    try eq("That was not done", s.win.dialog.title);
}

test "shares: of the time between two samples, of one processor; what is not counted is not shown" {
    var s: System = undefined;
    var list = programs;
    list[6].ticks = 15;
    try s.init(testing.allocator, 1000, &list, .{ .busy = 1000, .all = 8000 });
    defer s.win.deinit();
    try expect(s.win.now.busy == null and s.win.list.rows[0].share == null);
    // 800 ticks for four processors: 200 each. One used 150 of them, another began since, with
    // the number of one that had used 15, and used 20.
    s.cpu = .{ .busy = 1200, .all = 8800 };
    list[3].ticks = 250;
    list[6].started = 9000;
    list[6].ticks = 20;
    s.win.tick();
    try expect(s.win.now.busy.? == 250);
    var b: [80]u8 = undefined;
    // The busiest first, as it is sorted when it opens; then by name.
    try eq("56 70 60 50 1 40 55 ", s.order(&b));
    try expect(s.win.list.rows[0].share.? == 750 and s.win.list.rows[1].share.? == 100 and s.win.list.rows[2].share.? == 0);
    // Counters that go back say nothing.
    s.cpu = .{ .busy = 5, .all = 50 };
    s.win.tick();
    try expect(s.win.now.busy == null and s.win.list.rows[0].share == null);
    s.cpu = null;
    s.win.tick();
    try expect(!s.win.list.has_cpu and s.win.past.all.last() == null);
}

test "describe: the list is told as it is drawn: a name with what would not show spelled out, and memory that is only reserved" {
    var s: System = undefined;
    try s.init(testing.allocator, 1000, &programs, null);
    defer s.win.deinit();
    var memory: [zui.elements.size]u8 align(8) = undefined;
    zui.describe.window(&s.win.ui, &memory);
    try expect(std.mem.indexOf(u8, &memory, "a\\x1B[31mb") != null);
    try expect(std.mem.indexOf(u8, &memory, "\x1b[31m") == null);
    try expect(std.mem.indexOf(u8, &memory, "Reserved") != null);
}

/// Which thing has the name that is tried.
const Named = enum { program, owner, device };

/// The window's `page` with one thing called `name`, drawn and told.
fn named(what: Named, page: m.tabs.Page, name: []const u8, out: *zr.Surface, memory: *align(8) [zui.elements.size]u8) !void {
    var s: System = undefined;
    var list = programs[0..4].*;
    switch (what) {
        .program => list[2].name = name,
        .owner => list[2].owner = name,
        .device => {},
    }
    try s.init(testing.allocator, 1000, &list, null);
    defer s.win.deinit();
    if (what == .device) s.device = name;
    // The overview has its lists from 900 on.
    s.win.ui.resize(1100, 700);
    s.win.open(page);
    for (0..3) |_| {
        s.at += std.time.ns_per_s;
        s.win.tick();
    }
    s.win.ui.paintAll(out.*);
    @memset(memory, 0);
    zui.describe.window(&s.win.ui, memory);
}

test "names of programs, owners and devices: what does not show is spelled out, drawn and told" {
    const a = testing.allocator;
    const Row = struct { Named, m.tabs.Page, bool };
    for ([_]Row{
        .{ .program, .programs, true }, .{ .owner, .programs, true },    .{ .device, .disks, true },
        .{ .device, .network, true },   .{ .program, .overview, false },
    }) |row| {
        errdefer std.debug.print("{t} on {t}\n", .{ row[0], row[1] });
        var memory: [zui.elements.size]u8 align(8) = undefined;
        var one = try zr.Surface.init(a, 1100, 700);
        defer one.deinit(a);
        var other = try zr.Surface.init(a, 1100, 700);
        defer other.deinit(a);
        // Two that look the same unless they are spelled out.
        try named(row[0], row[1], "a\x16b", &one, &memory);
        try expect((std.mem.indexOf(u8, &memory, "a\\x16b") != null) == row[2]);
        try expect(std.mem.indexOf(u8, &memory, "a\x16b") == null);
        try named(row[0], row[1], "a\x19b", &other, &memory);
        try expect(!one.eql(other));
    }
}

test "the line below: a program and an owner by names that are safe" {
    var s: System = undefined;
    var list = programs;
    list[6].owner = "b\x1b[2Job";
    try s.init(testing.allocator, 1000, &list, null);
    defer s.win.deinit();
    for (s.win.list.rows, 0..) |p, i| {
        s.win.list.select(i);
        if (p.pid == 60) try eq("a\\x1B[31mb, number 60", s.win.status.text);
        if (p.pid == 70) try eq("Only b\\x1B[2Job can end this.", s.win.status.text);
    }
}

test "sorting by a click on a head, and the selection stays with its program" {
    var s: System = undefined;
    try s.init(testing.allocator, 1000, &programs, null);
    defer s.win.deinit();
    var b: [80]u8 = undefined;
    try eq("60 70 50 1 56 40 55 ", s.order(&b));
    s.key(sym.home);
    const t = s.win.list.node.bounds;
    const right: i32 = @intCast(t.right());
    s.click(right - 120, t.y + 8);
    try eq("50 55 40 56 1 60 70 ", s.order(&b));
    try expect(s.win.list.current().?.pid == 60);
    s.click(right - 120, t.y + 8);
    try eq("70 60 1 56 40 55 50 ", s.order(&b));
    s.click(right - 400, t.y + 8);
    try eq("1 40 50 55 56 60 70 ", s.order(&b));
    s.click(right - 300, t.y + 8);
    try eq("60 50 56 55 70 1 40 ", s.order(&b));
    s.click(t.x + 20, t.y + 8);
    s.click(t.x + 20, t.y + 8);
    try eq("55 40 56 1 50 70 60 ", s.order(&b));
    s.click(t.x + 20, t.y + 30);
    try expect(s.win.list.current().?.pid == 55);
    // By keys: the column to the right, over one that is not there, and to the left end.
    for (0..3) |_| s.key(sym.right);
    try expect(s.win.list.by == .memory);
    try eq("50 55 40 56 1 60 70 ", s.order(&b));
    s.key(sym.space);
    try eq("70 60 1 56 40 55 50 ", s.order(&b));
    for (0..9) |_| s.key(sym.right);
    try expect(s.win.list.by == .state);
    for (0..9) |_| s.key(sym.left);
    try eq("60 70 50 1 56 40 55 ", s.order(&b));
}

test "hostile: keys, clicks and programs that come and go; no signal without a yes, and every picture is whole" {
    var prng = std.Random.DefaultPrng.init(4);
    const r = prng.random();
    var list: [40]Process = undefined;
    for (&list, 0..) |*p, i| p.* = .{ .pid = @intCast(i + 1), .started = i, .name = "x", .uid = 1000, .owner = "alice" };
    var s: System = undefined;
    try s.init(testing.allocator, 1000, &list, .{ .busy = 1, .all = 10 });
    defer s.win.deinit();
    var a = try zr.Surface.init(testing.allocator, 720, 480);
    defer a.deinit(testing.allocator);
    var full = try zr.Surface.init(testing.allocator, 720, 480);
    defer full.deinit(testing.allocator);
    s.win.ui.paintAll(a);
    var bytes: [15]u8 = undefined;
    var sent: usize = 0;
    for (0..9000) |i| {
        var yes = false;
        const asks = s.asks();
        switch (r.uintLessThan(u8, 8)) {
            0...3 => {
                const keys = [_]u32{ sym.up, sym.down, sym.end, sym.home, sym.delete, sym.tab, sym.@"return", sym.escape, '1', '2', '6', '6', '6' };
                const k = keys[r.uintLessThan(usize, keys.len)];
                yes = asks and k == sym.@"return" and s.win.dialog.focused_button == 0;
                s.key(k);
            },
            4, 5 => {
                s.click(r.uintLessThan(u16, 720), r.uintLessThan(u16, 480));
                yes = asks;
            },
            6 => s.win.ui.dispatch(.{ .scroll = .{ .x = 300, .y = 300, .dy = @floatFromInt(r.intRangeAtMost(i8, -4, 4)) } }),
            else => {
                for (0..3) |_| {
                    r.bytes(&bytes);
                    const p = &list[r.uintLessThan(usize, list.len)];
                    p.* = .{ .pid = p.pid, .started = if (r.boolean()) p.started else i, .name = &bytes, .uid = if (r.boolean()) 1000 else 0, .owner = "o", .ticks = r.uintLessThan(u64, 1000), .virtual = r.int(u64), .resident = if (r.boolean()) r.int(u64) else 0, .state = r.enumValue(m.proc.State) };
                }
                s.cpu = if (r.uintLessThan(u8, 5) == 0) null else .{ .busy = r.uintLessThan(u64, 100), .all = 100 + r.uintLessThan(u64, 100) };
                s.list = list[0..r.uintAtMost(usize, list.len)];
                s.win.tick();
            },
        }
        if (s.len > 0) {
            try expect(yes);
            sent += 1;
            s.len = 0;
        }
        if (i % 4 == 0) _ = s.win.ui.paint(a);
        if (i % 20 == 0) {
            s.win.ui.paintAll(full);
            try expect(a.eql(full));
        }
    }
    errdefer std.debug.print("walk: {d} sent\n", .{sent});
    try expect(sent > 3);
}

test "pages by key and by click; nothing is ended where no program is seen" {
    var s: System = undefined;
    try s.init(testing.allocator, 1000, &programs, null);
    defer s.win.deinit();
    s.win.list.select(0);
    for (0..5) |i| {
        s.key('1' + @as(u32, @intCast(i)));
        try testing.expectEqual(i, @backingInt(s.win.tabs.page));
        s.key(sym.delete);
        try expect(!s.asks());
    }
    // The row of pages has the focus: arrows go along it.
    s.key(sym.right);
    try expect(s.win.tabs.page == .programs);
    s.key(sym.delete);
    try expect(s.asks());
    // Under a question the keys are the question's.
    s.key('1');
    try expect(s.asks() and s.win.tabs.page == .programs);
    s.key(sym.escape);
    s.click(20, 20);
    try expect(s.win.tabs.page == .overview);
}

test "every page at every size: whole, and drawn in parts the same as at once" {
    const a = testing.allocator;
    var s: System = undefined;
    try s.init(a, 1000, &programs, .{ .busy = 0, .all = 100 });
    defer s.win.deinit();
    var prng = std.Random.DefaultPrng.init(8);
    const r = prng.random();
    for ([_][2]u32{ .{ 1, 1 }, .{ 40, 900 }, .{ 640, 400 }, .{ 1300, 90 }, .{ 1100, 700 } }) |size| {
        var part = try zr.Surface.init(a, size[0], size[1]);
        defer part.deinit(a);
        var full = try zr.Surface.init(a, size[0], size[1]);
        defer full.deinit(a);
        s.win.ui.resize(size[0], size[1]);
        for (std.enums.values(m.tabs.Page)) |page| {
            s.win.open(page);
            for (0..12) |_| {
                s.devices = r.uintLessThan(usize, 5);
                s.at += r.uintLessThan(u64, 4) * std.time.ns_per_s;
                s.cpu = if (r.uintLessThan(u8, 6) == 0) null else .{ .busy = r.uintLessThan(u64, 1000), .all = 1000 + r.uintLessThan(u64, 9000) };
                s.win.tick();
                _ = s.win.ui.paint(part);
                s.win.ui.paintAll(full);
                try expect(part.eql(full));
            }
        }
    }
}

/// The page of the processors after ten seconds in which each of two worked `busy` hundredths of
/// the time, and waited `wait` nanoseconds of each second for the lock.
fn waited(a: std.mem.Allocator, busy: u64, wait: u64) !zr.Surface {
    var s: System = undefined;
    try s.init(a, 0, &programs, .{ .busy = 0, .all = 1000 });
    defer s.win.deinit();
    s.key('2');
    var cores: [2]m.sample.Core = @splat(.{ .cpu = .{ .busy = 0, .all = 0 }, .lock_wait = 0 });
    s.cores = &cores;
    for (0..10) |_| {
        s.at += std.time.ns_per_s;
        for (&cores) |*c| c.* = .{ .cpu = .{ .busy = c.cpu.?.busy + busy, .all = c.cpu.?.all + 100 }, .lock_wait = c.lock_wait.? + wait };
        s.win.tick();
    }
    const out = try zr.Surface.init(a, 720, 480);
    s.win.ui.paintAll(out);
    return out;
}

test "an idle processor shows no wait for the lock, and one that waits does" {
    const a = testing.allocator;
    for ([_]u64{ 0, 2 }) |busy| {
        var none = try waited(a, busy, 0);
        defer none.deinit(a);
        var little = try waited(a, busy, 2 * std.time.ns_per_ms);
        defer little.deinit(a);
        try expect(none.eql(little));
    }
    var none = try waited(a, 60, 0);
    defer none.deinit(a);
    var much = try waited(a, 60, 300 * std.time.ns_per_ms);
    defer much.deinit(a);
    try expect(!none.eql(much));
}
