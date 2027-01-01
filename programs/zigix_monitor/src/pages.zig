//! The pages of the window (../zmonitor_ui/src/view.zig), in characters.

const std = @import("std");
const tui = @import("zig_tui");
const data = @import("zmonitor_data");
const names = @import("names");
const theme = @import("theme.zig");
const draw = @import("draw.zig");
const state = @import("state.zig");
const services = @import("views/services.zig");
const logs = @import("views/logs.zig");
const Buffer = tui.Buffer;
const Rect = tui.Rect;
const Track = data.Track;
const Process = data.sample.Process;
const rank = data.rank;
const bytes = data.proc.bytes;
const State = state.State;

const uncounted = "Not counted by this system";
const no_sensor = "No sensor is read by this system";
const unused = "No disk was used yet";
/// What is said where the whole does not fit.
const shorter = [_][2][]const u8{ .{ uncounted, "Not counted" }, .{ no_sensor, "No sensor" }, .{ unused, "Not used" } };
const titles = [_][]const u8{ "Overview", "CPUs", "Memory", "Disks", "Network", "Programs", "Services", "Log" };

pub fn render(b: *Buffer, s: *State) void {
    b.clearStyle(theme.text);
    if (b.width < 30 or b.height < 6) {
        _ = b.writeStr(0, 0, "Too small: 30 by 6 at least", theme.text);
        return;
    }
    tabs(b, s);
    hints(b, s);
    const r = Rect.init(1, 2, b.width - 2, b.height - 4);
    switch (s.page) {
        .overview => overview(b, r, s),
        .cpus => {
            total(b, r, s);
            cells(b, below(r, 2), s, true);
        },
        .memory => {
            const side = if (r.width >= 100) r.width * 35 / 100 else 0;
            memory(b, .init(r.x, r.y, r.width - side - @min(side, 2), r.height), s);
            if (side > 0) list(b, .init(r.right() - side, r.y, side, r.height), s, .memory);
        },
        .disks => {
            diskSpace(b, r, s);
            devices(b, below(r, 2), s, .disk);
        },
        .network => devices(b, r, s, .card),
        .programs => programs(b, r, s),
        .services => services.render(b, r),
        .log => logs.render(b, r),
    }
}

/// `r` without its first `n` rows.
fn below(r: Rect, n: u16) Rect {
    const k = @min(n, r.height);
    return .init(r.x, r.y + k, r.width, r.height - k);
}

fn tabs(b: *Buffer, s: *const State) void {
    var x: u16 = 1;
    // On a narrow terminal the numbers alone, but for the page that is open.
    var full: usize = 1;
    for (titles) |t| full += t.len + 5;
    for (titles, 0..) |t, i| {
        const here = i == @backingInt(s.page);
        var buf: [24]u8 = undefined;
        const text = if (here or full <= b.width) std.fmt.bufPrint(&buf, " {d} {s} ", .{ i + 1, t }) catch "" else std.fmt.bufPrint(&buf, " {d} ", .{i + 1}) catch "";
        x += b.writeStr(x, 0, text, if (here) theme.chosen else theme.faint) + 1;
    }
    var buf: [64]u8 = undefined;
    if (s.now.uptime) |u| _ = draw.right(b, x, 0, (b.width - 1) -| x, uptime(&buf, u), theme.faint);
}

fn uptime(buf: *[64]u8, s: u64) []const u8 {
    const d = s / 86400;
    return (if (d > 0) std.fmt.bufPrint(buf, "Up {d} d {d}:{d:0>2}", .{ d, s / 3600 % 24, s / 60 % 60 }) else std.fmt.bufPrint(buf, "Up {d}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 })) catch "";
}

fn hints(b: *Buffer, s: *const State) void {
    const y = b.height - 1;
    const text = switch (s.page) {
        .programs => "\u{2190}\u{2192} column  Space order  \u{2191}\u{2193} scroll  1-8 page  q quit",
        .log => "\u{2191}\u{2193} scroll  \u{2190}\u{2192} page  q quit",
        else => "1-8 or \u{2190}\u{2192} page  q quit",
    };
    const n = b.writeStr(1, y, text, theme.faint);
    var buf: [64]u8 = undefined;
    if (s.own()) |o| _ = draw.right(b, n + 3, y, (b.width - 1) -| (n + 3), std.fmt.bufPrint(&buf, "This monitor: {d}.{d} % of one CPU", .{ o / 10, o % 10 }) catch "", theme.faint);
}

fn overview(b: *Buffer, r: Rect, s: *const State) void {
    const side: u16 = if (r.width >= 110) @min(r.width * 34 / 100, 60) else 0;
    // Without room beside it, the busiest programs are below.
    const foot: u16 = if (side == 0 and r.height >= 18) @max(5, r.height / 4) else 0;
    const m = Rect.init(r.x, r.y, r.width - side - @min(side, 2), r.height - foot);
    const top = @max(3, m.height * 45 / 100);
    total(b, m, s);
    cells(b, .init(m.x, m.y + 1, m.width, top -| 2), s, false);
    const rest = below(m, top);
    const half = (rest.width - 2) / 2;
    const h1 = (rest.height + 1) / 2;
    const h2 = rest.height - h1;
    const x2 = rest.x + half + 2;
    const w2 = rest.width - half - 2;
    memory(b, .init(rest.x, rest.y, half, h1 -| 1), s);
    pair(b, .init(x2, rest.y, w2, h1 -| 1), "Disks", .{ "Read", "Written" }, .{ &s.past.disks.in, &s.past.disks.out }, if (!s.past.disks.known) uncounted else if (s.past.disks.len == 0) unused else null);
    pair(b, .init(rest.x, rest.y + h1, half, h2 -| 1), "Network", .{ "Received", "Sent" }, .{ &s.past.cards.in, &s.past.cards.out }, if (!s.past.cards.known) uncounted else if (s.past.cards.len == 0) "No network card" else null);
    heat(b, .init(x2, rest.y + h1, w2, h2 -| 1), s);
    if (foot > 0) list(b, .init(r.x, r.bottom() - foot, r.width, foot), s, .share);
    if (side > 0) {
        const x = r.right() - side;
        const upper = r.height * 60 / 100;
        list(b, .init(x, r.y, side, upper -| 1), s, .share);
        list(b, .init(x, r.y + upper, side, r.height - upper), s, .memory);
    }
}

/// The line over the CPUs: all of them, and what the two colours are.
fn total(b: *Buffer, r: Rect, s: *const State) void {
    const p = &s.past;
    var buf: [160]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var x = r.x + b.writeStr(r.x, r.y, "CPUs  ", theme.strong);
    if (s.now.cpu == null) {
        _ = draw.write(b, x, r.y, r.right() -| x, "Load is not counted by this system", theme.faint);
        return;
    }
    if (p.all.last()) |a| w.print("{d:.0} % of {d}", .{ a, p.cpus.len }) catch {};
    var sum: u64 = 0;
    var n: u64 = 0;
    for (p.cpus) |c| {
        sum +|= c.kilohertz orelse continue;
        n += 1;
    }
    if (n > 0) w.print("   {d}.{d} GHz", .{ sum / n / 1_000_000, sum / n / 100_000 % 10 }) catch {};
    if (p.heat.last()) |d| w.print("   {d:.0} \u{b0}C", .{d}) catch {};
    if (s.now.watts) |v| w.print("   {d} W", .{v}) catch {};
    if (s.now.queue) |q| w.print("   {d} waiting", .{q}) catch {};
    x += draw.write(b, x, r.y, r.right() -| x, w.buffered(), theme.text);
    if (!p.lock_wait_known) return;
    const legend = "\u{2588} Busy  \u{2588} Waiting for a lock";
    const len = tui.stringWidth(legend);
    if (x + 3 + len > r.right()) return;
    x = @intCast(r.right() - len);
    b.setChar(x, r.y, 0x2588, .{ .fg = theme.first });
    x += 2 + b.writeStr(x + 2, r.y, "Busy  ", theme.faint);
    b.setChar(x, r.y, 0x2588, .{ .fg = theme.second });
    _ = b.writeStr(x + 2, r.y, "Waiting for a lock", theme.faint);
}

/// A curve for each CPU; one square for each if there are too many for that.
fn cells(b: *Buffer, r: Rect, s: *const State, more: bool) void {
    const all = s.past.cpus;
    if (all.len == 0 or r.height == 0 or s.now.cpu == null) return;
    const gap = 2;
    var cols: usize = if (all.len <= 2) all.len else if (all.len <= 4) 2 else if (all.len <= 16) 4 else if (all.len <= 64) 8 else 16;
    while (cols > 1 and (r.width + gap) / cols < 17) cols -= 1;
    while (std.math.divCeil(usize, all.len, cols) catch unreachable > r.height) cols += 1; // zig-lens-ignore: CATCH-UNREACHABLE cols is one at least
    const each: usize = (r.width + gap) / cols;
    if (each < 13) return squares(b, r, s);
    const w: u16 = @intCast(each - gap);
    const rows = (all.len + cols - 1) / cols;
    const h = r.height / rows;
    // With room for it, a line for the numbers, and else they are beside the curve.
    const head = h >= 4 and w >= 14;
    const tall: u16 = @intCast(if (h >= 3) h - 1 else h);
    for (all, 0..) |*c, i| {
        const x: u16 = @intCast(r.x + (i % cols) * each);
        const y: u16 = @intCast(r.y + (i / cols) * h);
        var buf: [80]u8 = undefined;
        var o: std.Io.Writer = .fixed(&buf);
        o.print("{d}", .{i}) catch {};
        if (more and head) {
            if (c.kilohertz) |k| o.print("  {d}.{d} GHz", .{ k / 1_000_000, k / 100_000 % 10 }) catch {};
            if (c.celsius) |d| o.print("  {d} \u{b0}C", .{d}) catch {};
        }
        var n: [16]u8 = undefined;
        const busy = if (c.busy.last()) |v| std.fmt.bufPrint(&n, "{d:.0} %", .{v}) catch "" else "";
        const area = if (head) over: {
            _ = draw.write(b, x, y, draw.right(b, x, y, w, busy, theme.text) -| 1, o.buffered(), theme.faint);
            break :over Rect.init(x, y + 1, w, tall - 1);
        } else beside: {
            _ = draw.right(b, x, y, 3, o.buffered(), theme.faint);
            _ = draw.right(b, x + w - 5, y, 5, busy, theme.text);
            break :beside Rect.init(x + 4, y, w - 4 - 6, tall);
        };
        draw.chart(b, area, .{ .track = &c.busy, .ink = theme.first }, .{ .track = &c.lock_wait, .ink = theme.second }, 0, 100);
    }
}

fn squares(b: *Buffer, r: Rect, s: *const State) void {
    for (s.past.cpus, 0..) |*c, i| {
        const y = i / r.width;
        if (y >= r.height) return;
        draw.chart(b, .init(@intCast(r.x + i % r.width), @intCast(r.y + y), 1, 1), .{ .track = &c.busy, .ink = theme.first }, .{ .track = &c.lock_wait, .ink = theme.second }, 0, 100);
    }
}

/// A title and what is said at its right. Where the curve goes.
fn panel(b: *Buffer, r: Rect, title: []const u8, said: []const u8) Rect {
    if (r.height == 0) return r;
    const n = b.writeTruncated(r.x, r.y, r.width, title, theme.strong);
    const room = r.width -| (n + 2);
    const short: []const u8 = if (tui.stringWidth(said) <= room) said else for (shorter) |x| {
        if (said.ptr == x[0].ptr) break x[1];
    } else said;
    if (room > 0) _ = draw.write(b, r.x + n + 2, r.y, room, short, theme.text);
    return below(r, 1);
}

/// With room for them, what the top and bottom stand for, and since when.
fn scaled(b: *Buffer, r: Rect, under: draw.Curve, lo: f32, hi: f32, top: []const u8, bottom: []const u8) void {
    if (r.height < 5 or r.width < 40) return draw.chart(b, r, under, null, lo, hi);
    const left = 11;
    const a = Rect.init(r.x + left, r.y, @min(r.width - left, Track.size), r.height - 1);
    _ = draw.right(b, r.x, a.y, left - 1, top, theme.faint);
    _ = draw.right(b, r.x, a.bottom() - 1, left - 1, bottom, theme.faint);
    draw.chart(b, a, under, null, lo, hi);
    var buf: [32]u8 = undefined;
    _ = b.writeStr(a.x, a.bottom(), if (a.width == Track.size) "2 minutes ago" else std.fmt.bufPrint(&buf, "{d} seconds ago", .{a.width - 1}) catch "", theme.faint);
    _ = draw.right(b, a.right() - 3, a.bottom(), 3, "now", theme.faint);
}

fn memory(b: *Buffer, r: Rect, s: *const State) void {
    const m = s.now.memory orelse {
        _ = panel(b, r, "Memory", uncounted);
        return;
    };
    var x: [3][32]u8 = undefined;
    var buf: [120]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print("{s} of {s} used", .{ bytes(&x[0], m.total - m.free), bytes(&x[1], m.total) }) catch {};
    const plain = w.end;
    if (s.now.cache) |c| w.print(", {s} cache", .{bytes(&x[2], c)}) catch {};
    if (w.end + "Memory  ".len > r.width) w.end = plain;
    const a = panel(b, r, "Memory", w.buffered());
    if (m.total > 0) scaled(b, a, .{ .track = &s.past.memory, .ink = theme.first }, 0, @floatFromInt(m.total), bytes(&x[1], m.total), "0");
}

fn heat(b: *Buffer, r: Rect, s: *const State) void {
    if (!s.past.heat_known) {
        _ = panel(b, r, "Temperature", no_sensor);
        return;
    }
    var buf: [48]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    if (r.width >= 52) if (s.now.chipset) |d| w.print("chipset {d} \u{b0}C   ", .{d}) catch {};
    if (s.past.heat.last()) |d| w.print("hottest CPU {d:.0} \u{b0}C", .{d}) catch {};
    const a = panel(b, r, "Temperature", w.buffered());
    scaled(b, a, .{ .track = &s.past.heat, .ink = theme.first }, 20, 100, "100 \u{b0}C", "20 \u{b0}C");
}

fn speed(buf: *[48]u8, v: f32) []const u8 {
    var x: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/s", .{bytes(&x, @intFromFloat(std.math.clamp(v, 0, 1e18)))}) catch "";
}

/// Two curves of one scale, one above the other, or side by side in a single row.
/// `why`: what is said instead.
fn pair(b: *Buffer, r: Rect, title: []const u8, what: [2][]const u8, tracks: [2]*const Track, why: ?[]const u8) void {
    var a = panel(b, r, title, why orelse "");
    if (why != null or r.height == 0) return;
    const inks = [_]tui.Color{ theme.first, theme.second };
    var x: u16 = @intCast(r.x + tui.stringWidth(title) + 2);
    // In a narrow panel the colours have only their numbers.
    const words = r.width >= 50;
    for (tracks, what, inks) |t, name, ink| {
        var n: [48]u8 = undefined;
        var buf: [96]u8 = undefined;
        const v = if (t.last()) |v| speed(&n, v) else "";
        const text = if (words or v.len == 0) std.fmt.bufPrint(&buf, "{s} {s}", .{ name, v }) catch "" else v;
        if (x + 2 + tui.stringWidth(text) > r.right()) break;
        b.setChar(x, r.y, 0x2588, .{ .fg = ink });
        x += 4 + b.writeStr(x + 2, r.y, text, theme.text);
    }
    if (a.height == 0) return;
    var n: [48]u8 = undefined;
    const hi = @max(1000, @max(tracks[0].most(), tracks[1].most()));
    if (a.height == 1) {
        const half = (a.width - 1) / 2;
        for (tracks, inks, 0..) |t, ink, i| draw.chart(b, .init(@intCast(a.x + i * (half + 1)), a.y, half, 1), .{ .track = t, .ink = ink }, null, 0, hi);
        return;
    }
    const upper = a.height / 2;
    draw.chart(b, columns(a, upper), .{ .track = tracks[0], .ink = inks[0] }, null, 0, hi);
    a = below(a, upper);
    if (a.height < 5 or a.width < 40) return draw.chart(b, a, .{ .track = tracks[1], .ink = inks[1] }, null, 0, hi);
    _ = draw.right(b, r.x, r.y + 1, 10, speed(&n, hi), theme.faint);
    scaled(b, a, .{ .track = tracks[1], .ink = inks[1] }, 0, hi, speed(&n, hi), "0");
}

/// The same columns that `scaled` has for the curve below.
fn columns(a: Rect, upper: u16) Rect {
    if (a.height - upper < 5 or a.width < 40) return .init(a.x, a.y, a.width, upper);
    return .init(a.x + 11, a.y, @min(a.width - 11, Track.size), upper);
}

fn diskSpace(b: *Buffer, r: Rect, s: *const State) void {
    const title = "Space on the system's disk";
    const m = s.now.disk orelse {
        _ = panel(b, r, title, "Not known");
        return;
    };
    var x: [2][32]u8 = undefined;
    var buf: [80]u8 = undefined;
    const said = std.fmt.bufPrint(&buf, "{s} of {s} used", .{ bytes(&x[0], m.total - m.free), bytes(&x[1], m.total) }) catch "";
    _ = panel(b, r, title, said);
    const from: u16 = @intCast(title.len + 2 + said.len + 2);
    if (from + 10 <= r.width) draw.bar(b, r.x + from, r.y, @min(40, r.width - from), m.total - m.free, m.total);
}

const Kind = enum { disk, card };

fn devices(b: *Buffer, r: Rect, s: *const State, kind: Kind) void {
    const d = if (kind == .disk) &s.past.disks else &s.past.cards;
    if (!d.known or d.len == 0) {
        _ = panel(b, r, if (kind == .disk) "Disks" else "Network", if (!d.known) uncounted else if (kind == .disk) unused else "No network card");
        return;
    }
    // Four rows at least for each; those that do not fit are said to be there.
    const fit = @max(1, @min(d.len, r.height / 4));
    const h: u16 = @intCast(r.height / fit);
    for (d.slice()[0..fit], 0..) |*x, i| {
        const y: u16 = @intCast(r.y + i * h);
        var safe: [names.max_shown]u8 = undefined;
        const what: [2][]const u8 = if (kind == .disk) .{ "Read", "Written" } else .{ "Received", "Sent" };
        var buf: [160]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        if (kind == .disk) {
            if (x.busy) |v| w.print("Busy {d:.0} %   ", .{v}) catch {};
            if (x.ins) |v| w.print("{d:.0} reads a second   ", .{v}) catch {};
            if (x.outs) |v| w.print("{d:.0} writes a second", .{v}) catch {};
            x.writeHealth(&w) catch {};
        } else {
            if (x.ins) |v| w.print("{d:.0} frames a second in   ", .{v}) catch {};
            if (x.outs) |v| w.print("{d:.0} out   ", .{v}) catch {};
            w.print("{d} damaged, {d} dropped since start", .{ x.errors, x.dropped }) catch {};
        }
        const whole = Rect.init(r.x, y, r.width, h -| 1);
        pair(b, .init(r.x, y, r.width, whole.height -| 1), names.safe(&safe, x.name()), what, .{ &x.in, &x.out }, null);
        if (whole.height > 1) _ = draw.write(b, r.x, whole.bottom() - 1, r.width, w.buffered(), theme.faint);
    }
    if (fit < d.len) {
        var buf: [32]u8 = undefined;
        _ = b.writeStr(r.x, r.bottom() - 1, std.fmt.bufPrint(&buf, "and {d} more", .{d.len - fit}) catch "", theme.faint);
    }
}

fn share(buf: *[32]u8, v: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}.{d} %", .{ v / 10, v % 10 }) catch "";
}

/// Programs with a bar for how much each has.
fn list(b: *Buffer, r: Rect, s: *const State, what: rank.What) void {
    const all = s.now.list.items;
    const reserved = rank.reservedOnly(all);
    if (what == .share and s.now.cpu == null) {
        _ = panel(b, r, "Busiest programs", uncounted);
        return;
    }
    const a = if (what == .share) panel(b, r, "Busiest programs", "of one CPU") else panel(b, r, "Most memory", if (reserved) "reserved" else "in use");
    var picked: [128]Process = undefined;
    var shown = rank.pick(picked[0..@min(picked.len, a.height)], all, what);
    // One that did nothing is not among the busiest.
    if (what == .share) while (shown.len > 0 and shown[shown.len - 1].share.? == 0) {
        shown.len -= 1;
    };
    var most: u64 = if (what == .share) 1000 else 1;
    const value = struct {
        fn of(p: Process, w: rank.What, res: bool) u64 {
            return if (w == .share) p.share orelse 0 else if (res) p.virtual else p.resident;
        }
    }.of;
    for (shown) |p| most = @max(most, value(p, what, reserved));
    const name: u16 = @min(24, a.width * 45 / 100);
    for (shown, 0..) |p, i| {
        const y: u16 = @intCast(a.y + i);
        var safe: [names.max_shown]u8 = undefined;
        var n: [32]u8 = undefined;
        const v = value(p, what, reserved);
        _ = draw.write(b, a.x, y, name, names.safe(&safe, p.name), theme.text);
        _ = draw.right(b, a.right() - 9, y, 9, if (what == .share) share(&n, v) else bytes(&n, v), theme.text);
        if (a.width > name + 12) draw.bar(b, a.x + name + 1, y, @min(60, a.width - name - 12), v, most);
    }
}

const Place = struct { column: rank.Column, head: []const u8, width: u16, right: bool };
const places = [_]Place{
    .{ .column = .pid, .head = "Number", .width = 8, .right = true },
    .{ .column = .owner, .head = "User", .width = 10, .right = false },
    .{ .column = .cpu, .head = "CPU", .width = 9, .right = true },
    .{ .column = .memory, .head = "Memory", .width = 9, .right = true },
    .{ .column = .state, .head = "State", .width = 11, .right = false },
};

fn programs(b: *Buffer, r: Rect, s: *State) void {
    s.room = @max(1, r.height -| 1);
    const all = s.now.list.items;
    s.top = @min(s.top, all.len -| s.room);
    const resident = s.hasResident();
    b.fill(.init(r.x, r.y, r.width, 1), .{ .style = theme.faint });
    // The columns at the right end that fit beside a name of fourteen.
    var first: usize = 0;
    var used: u16 = 0;
    for (places) |p| used += p.width + 1;
    while (first < places.len and used + 14 > r.width) : (first += 1) used -= places[first].width + 1;
    const name = r.width - used;
    heading(b, r.x, r.y, name, "Name", s, .name, false);
    var x = r.x + name + 1;
    for (places[first..]) |p| {
        heading(b, x, r.y, p.width, if (p.column == .memory and !resident) "Reserved" else p.head, s, p.column, p.right);
        x += p.width + 1;
    }
    for (all[s.top..][0..@min(all.len - s.top, r.height -| 1)], 0..) |p, i| {
        const y: u16 = @intCast(r.y + 1 + i);
        var safe: [names.max_shown]u8 = undefined;
        _ = draw.write(b, r.x, y, name, names.safe(&safe, p.name), theme.text);
        x = r.x + name + 1;
        for (places[first..]) |c| {
            var n: [32]u8 = undefined;
            const text: []const u8 = switch (c.column) {
                .name => "",
                .pid => std.fmt.bufPrint(&n, "{d}", .{p.pid}) catch "",
                .owner => names.safe(&safe, p.owner),
                .cpu => if (p.share) |v| share(&n, v) else if (s.now.cpu == null) "-" else "",
                .memory => bytes(&n, if (resident) p.resident else p.virtual),
                .state => switch (p.state) {
                    .running => "running",
                    .sleeping => "sleeping",
                    .waiting => "for a disk",
                    .stopped => "stopped",
                    .zombie => "ended",
                    .other => "",
                },
            };
            if (c.right) _ = draw.right(b, x, y, c.width, text, theme.text) else _ = draw.write(b, x, y, c.width, text, theme.text);
            x += c.width + 1;
        }
    }
}

fn heading(b: *Buffer, x: u16, y: u16, w: u16, text: []const u8, s: *const State, c: rank.Column, right: bool) void {
    var buf: [24]u8 = undefined;
    const here = s.by == c;
    const t = if (here) std.fmt.bufPrint(&buf, "{s}{s}", .{ text, if (s.up) "\u{2193}" else "\u{2191}" }) catch text else text;
    const style = if (here) theme.strong else theme.faint;
    if (right) _ = draw.right(b, x, y, w, t, style) else _ = draw.write(b, x, y, w, t, style);
}
