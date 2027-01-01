//! The pages with curves: all of it at one look, and processors, memory, disks and network by
//! themselves. A page is a number of parts, and at each sample only those are drawn again of which
//! something shown has changed.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const names = @import("names");
const ground = @import("card.zig");
const plot = @import("plot.zig");
const history = @import("history.zig");
const sample = @import("sample.zig");
const rank = @import("rank.zig");
const bytes = @import("table.zig").bytes;
const Page = @import("tabs.zig").Page;
const Process = sample.Process;
const Rect = zr.Rect;
const Track = plot.Track;

/// The two colours of curves: told apart by those who see red and green alike, on the card of
/// their theme.
pub const Inks = struct {
    first: zr.Pixel,
    second: zr.Pixel,

    pub fn of(t: zui.Theme) Inks {
        const light = @as(u32, zr.color.red(t.card)) + zr.color.green(t.card) + zr.color.blue(t.card) > 384;
        return if (light) .{ .first = zr.color.rgb(0x257de0), .second = zr.color.rgb(0xf47230) } else .{ .first = zr.color.rgb(0x6a9bf0), .second = zr.color.rgb(0xe76624) };
    }
};

const gap = 8;
const pad = 14;
/// The size of the two numbers that are looked at first: the processors' share, and the memory in use.
const large = 48;
const row_h = 28;
/// Programs in a list, at most.
const listed = 40;

const Kind = enum { back, total, cpu, memory, disks, network, heat, busiest, largest, disk, card, space };
const Part = struct { kind: Kind, i: u16 = 0, r: Rect };
const most_parts = sample.most_cpus + 16;

pub const View = struct {
    node: zui.Node = .{},
    page: Page = .overview,
    past: *const history.Past,
    now: *const sample.Sample,
    busiest_buf: [listed]Process = undefined,
    largest_buf: [listed]Process = undefined,
    busiest: []const Process = &.{},
    largest: []const Process = &.{},
    /// What was shown of each part, as a hash.
    shown: [most_parts]u64 = @splat(0),
    n_shown: usize = 0,

    pub fn widget(self: *View) zui.Widget {
        return zui.widget.make(View, self);
    }

    /// After each sample.
    pub fn changed(self: *View) void {
        self.busiest = pick(&self.busiest_buf, self.now.list.items, .share);
        self.largest = pick(&self.largest_buf, self.now.list.items, .memory);
        var buf: [most_parts]Part = undefined;
        const all = self.parts(&buf);
        const same = all.len == self.n_shown;
        self.n_shown = all.len;
        for (all, self.shown[0..all.len]) |x, *h| {
            const new = self.hash(x);
            if (same and new == h.*) continue;
            h.* = new;
            if (self.node.ui) |u| u.damage(x.r);
        }
        if (!same) self.node.invalidate();
    }

    pub fn open(self: *View, page: Page) void {
        self.page = page;
        self.n_shown = 0;
    }

    // ---- where everything is ---------------------------------------------------------------

    fn parts(self: *const View, out: *[most_parts]Part) []const Part {
        var n: usize = 0;
        const b = self.node.bounds;
        const add = struct {
            fn add(o: *[most_parts]Part, k: *usize, kind: Kind, i: usize, r: Rect) void {
                if (r.w < 40 or r.h < 12 or k.* == o.len) return;
                o[k.*] = .{ .kind = kind, .i = @intCast(i), .r = r };
                k.* += 1;
            }
        }.add;
        switch (self.page) {
            .programs => {},
            .overview => {
                // The lists have a page of their own: a small window leaves them out.
                const side = if (b.w < 900) -gap else std.math.clamp(@divTrunc(b.w * 3, 10), 300, 560);
                const w = b.w - side - gap;
                const top = @divTrunc(b.h * 48, 100);
                const back = Rect.init(b.x, b.y, w, top);
                const wide: i32 = if (w < 560) 140 else 186;
                add(out, &n, .back, 0, back);
                add(out, &n, .total, 0, Rect.init(back.x + 1, back.y + 1, wide, back.h - 2));
                self.cells(out, &n, Rect.init(back.x + wide + pad, back.y + 10, w - wide - 2 * pad, back.h - 20));
                const half = @divTrunc(w - gap, 2);
                // With its large number the memory needs the more room of the two.
                const left = if (w >= 600) @divTrunc((w - gap) * 58, 100) else half;
                const h = @divTrunc((b.h - top - 2 * gap) * 54, 100);
                const y1 = b.y + top + gap;
                const y2 = y1 + h + gap;
                const h2 = b.y + b.h - y2;
                add(out, &n, .memory, 0, Rect.init(b.x, y1, left, h));
                add(out, &n, .disks, 0, Rect.init(b.x + left + gap, y1, w - left - gap, h));
                add(out, &n, .network, 0, Rect.init(b.x, y2, half, h2));
                add(out, &n, .heat, 0, Rect.init(b.x + half + gap, y2, w - half - gap, h2));
                const x = b.x + b.w - side;
                const upper = @divTrunc(b.h * 60, 100);
                add(out, &n, .busiest, 0, Rect.init(x, b.y, side, upper));
                add(out, &n, .largest, 0, Rect.init(x, b.y + upper + gap, side, b.h - upper - gap));
            },
            .cpus => {
                add(out, &n, .back, 0, b);
                add(out, &n, .total, 0, Rect.init(b.x + 1, b.y + 1, @min(186, b.w - 2), b.h - 2));
                self.cells(out, &n, Rect.init(b.x + 200, b.y + 10, b.w - 200 - pad, b.h - 20));
            },
            .memory => {
                const side = if (b.w < 900) -gap else @divTrunc(b.w * 35, 100);
                add(out, &n, .memory, 0, Rect.init(b.x, b.y, b.w - side - gap, b.h));
                add(out, &n, .largest, 0, Rect.init(b.x + b.w - side, b.y, side, b.h));
            },
            .disks => {
                add(out, &n, .space, 0, Rect.init(b.x, b.y, b.w, 40));
                const r = Rect.init(b.x, b.y + 40 + gap, b.w, b.h - 40 - gap);
                if (self.past.disks.len == 0) add(out, &n, .disks, 0, r);
                for (0..self.past.disks.len) |i| add(out, &n, .disk, i, grid(r, self.past.disks.len, i));
            },
            .network => {
                if (self.past.cards.len == 0) add(out, &n, .network, 0, b);
                for (0..self.past.cards.len) |i| add(out, &n, .card, i, grid(b, self.past.cards.len, i));
            },
        }
        return out[0..n];
    }

    fn cells(self: *const View, out: *[most_parts]Part, n: *usize, r: Rect) void {
        const many: i32 = @intCast(@min(self.past.cpus.len, sample.most_cpus));
        if (many == 0 or self.now.cpu == null) return;
        const cols: i32 = if (many <= 2) many else if (many <= 4) 2 else if (many <= 16) 4 else if (many <= 64) 8 else 16;
        const rows = @divTrunc(many + cols - 1, cols);
        const w = @divTrunc(r.w - (cols - 1) * pad, cols);
        const h = @divTrunc(r.h - (rows - 1) * gap, rows);
        if (w < 12 or h < 6) return;
        for (0..@intCast(many)) |i| {
            const k: i32 = @intCast(i);
            if (n.* == out.len) return;
            out[n.*] = .{ .kind = .cpu, .i = @intCast(i), .r = Rect.init(r.x + @rem(k, cols) * (w + pad), r.y + @divTrunc(k, cols) * (h + gap), w, h) };
            n.* += 1;
        }
    }

    /// The `i`th of `n` that share `r`, in one column or two.
    fn grid(r: Rect, n: usize, i: usize) Rect {
        const cols: i32 = if (n > 2) 2 else 1;
        const rows = @divTrunc(@as(i32, @intCast(n)) + cols - 1, cols);
        const k: i32 = @intCast(i);
        const w = @divTrunc(r.w - (cols - 1) * gap, cols);
        const h = @divTrunc(r.h - (rows - 1) * gap, rows);
        return Rect.init(r.x + @rem(k, cols) * (w + gap), r.y + @divTrunc(k, cols) * (h + gap), w, h);
    }

    // ---- what is shown ---------------------------------------------------------------------

    fn hash(self: *const View, x: Part) u64 {
        var h = std.hash.Wyhash.init(@backingInt(x.kind));
        const p = self.past;
        switch (x.kind) {
            .back => one(&h, self.now.cpu != null),
            .total => {
                one(&h, p.all.last());
                one(&h, p.heat.last());
                one(&h, self.megahertz());
                one(&h, p.lock_wait_known);
                one(&h, .{ self.now.queue, self.now.watts });
                one(&h, p.cpus.len);
            },
            .cpu => {
                const c = &p.cpus[x.i];
                track(&h, &c.busy);
                track(&h, &c.lock_wait);
                one(&h, .{ c.kilohertz, c.celsius, c.queue });
            },
            .memory => {
                track(&h, &p.memory);
                one(&h, self.now.cache);
                one(&h, if (self.now.memory) |m| m.total else null);
            },
            .disks => {
                track(&h, &p.disks.in);
                track(&h, &p.disks.out);
                one(&h, self.now.disk);
                one(&h, p.disks.known);
            },
            .network => {
                track(&h, &p.cards.in);
                track(&h, &p.cards.out);
                one(&h, p.cards.known);
            },
            .heat => {
                track(&h, &p.heat);
                one(&h, self.now.chipset);
            },
            .busiest => for (self.busiest) |q| {
                h.update(q.name);
                one(&h, q.share);
            },
            .largest => for (self.largest) |q| {
                h.update(q.name);
                one(&h, .{ q.resident, q.virtual });
            },
            .disk, .card => {
                const d = if (x.kind == .disk) &p.disks.all[x.i] else &p.cards.all[x.i];
                h.update(d.name());
                track(&h, &d.in);
                track(&h, &d.out);
                one(&h, .{ d.ins, d.outs, d.busy, d.errors, d.dropped });
                one(&h, .{ d.celsius, d.worn, d.failures });
            },
            .space => one(&h, self.now.disk),
        }
        return h.final();
    }

    fn one(h: *std.hash.Wyhash, v: anytype) void {
        // By its text: a number and none, and what lies between a structure's fields, have bytes of
        // their own that nobody set.
        var buf: [256]u8 = undefined;
        h.update(std.fmt.bufPrint(&buf, "{any};", .{v}) catch "");
    }
    fn track(h: *std.hash.Wyhash, t: *const Track) void {
        h.update(std.mem.sliceAsBytes(t.values[t.first..]));
        h.update(std.mem.sliceAsBytes(t.values[0..t.first]));
    }

    /// Of all processors that tell it, the mean.
    fn megahertz(self: *const View) ?u64 {
        var sum: u64 = 0;
        var n: u64 = 0;
        for (self.past.cpus) |c| {
            sum +|= c.kilohertz orelse continue;
            n += 1;
        }
        return if (n == 0) null else sum / n / 1000;
    }

    /// The parts by their titles, and the newest number of each processor. The curves are not told.
    pub fn describe(self: *View, v: zui.describe.View) zui.describe.View {
        var buf: [most_parts]Part = undefined;
        for (self.parts(&buf)) |x| {
            var safe: [names.max_shown]u8 = undefined;
            var name: [16]u8 = undefined;
            var value: [16]u8 = undefined;
            const title: []const u8 = switch (x.kind) {
                .back => continue,
                .total => "CPUs",
                .cpu => std.fmt.bufPrint(&name, "CPU {d}", .{x.i}) catch "",
                .memory => "Memory",
                .disks => "Disks",
                .network => "Network",
                .heat => "Temperature",
                .busiest => "Busiest programs",
                .largest => "Most memory",
                .disk => names.safe(&safe, self.past.disks.all[x.i].name()),
                .card => names.safe(&safe, self.past.cards.all[x.i].name()),
                .space => "Space on the system's disk",
            };
            const load = switch (x.kind) {
                .total => self.past.all.last(),
                .cpu => self.past.cpus[x.i].busy.last(),
                else => null,
            };
            _ = v.add(.{ .role = .text, .at = x.r, .name = .{ .text = title }, .value = .{ .text = if (load) |l| std.fmt.bufPrint(&value, "{d:.0} %", .{l}) catch "" else "" } });
        }
        return v;
    }

    pub fn paint(self: *View, p: *zui.Painter) void {
        var buf: [most_parts]Part = undefined;
        for (self.parts(&buf)) |x| if (p.visible(x.r)) self.part(p, x);
    }

    fn part(self: *View, p: *zui.Painter, x: Part) void {
        const past = self.past;
        const r = x.r;
        switch (x.kind) {
            .back => {
                const q = card(p, r);
                if (self.now.cpu == null) word(q, r, "Load is not counted by this system");
            },
            .total => self.total(p.clipped(r), r),
            .cpu => self.cpu(p.clipped(r.inset(-2)), r, x.i),
            .memory => self.memory(p, r),
            .disks => {
                const q = self.pair(p, r, "Disks", .{ "Read", "Written" }, .{ &past.disks.in, &past.disks.out }, if (!past.disks.known) "Not counted by this system" else if (past.disks.len == 0) "No disk was used yet" else null, 0);
                _ = q;
            },
            .network => _ = self.pair(p, r, "Network", .{ "Received", "Sent" }, .{ &past.cards.in, &past.cards.out }, if (!past.cards.known) "Not counted by this system" else if (past.cards.len == 0) "No network card" else null, 0),
            .heat => self.heat(p, r),
            .busiest => list(p, r, "Busiest programs", self.busiest, .share, self.now),
            .largest => list(p, r, "Most memory", self.largest, .memory, self.now),
            .disk, .card => {
                const d = if (x.kind == .disk) &past.disks.all[x.i] else &past.cards.all[x.i];
                var safe: [names.max_shown]u8 = undefined;
                const what: [2][]const u8 = if (x.kind == .disk) .{ "Read", "Written" } else .{ "Received", "Sent" };
                const q = self.pair(p, r, names.safe(&safe, d.name()), what, .{ &d.in, &d.out }, null, 20);
                var b: [160]u8 = undefined;
                var w: std.Io.Writer = .fixed(&b);
                if (x.kind == .disk) {
                    if (d.busy) |v| w.print("Busy {d:.0} %   ", .{v}) catch {};
                    if (d.ins) |v| w.print("{d:.0} reads a second   ", .{v}) catch {};
                    if (d.outs) |v| w.print("{d:.0} writes a second", .{v}) catch {};
                    d.writeHealth(&w) catch {};
                } else {
                    if (d.ins) |v| w.print("{d:.0} frames a second in   ", .{v}) catch {};
                    if (d.outs) |v| w.print("{d:.0} out   ", .{v}) catch {};
                    w.print("{d} damaged, {d} dropped since start", .{ d.errors, d.dropped }) catch {};
                }
                write(q, Rect.init(r.x + pad, r.y + 30, r.w - 2 * pad, 18), w.buffered(), 12, q.ui.theme.ink2, .left);
            },
            .space => {
                const t = p.ui.theme;
                const q = card(p, r);
                const line = Rect.init(r.x + pad, r.y + 8, r.w - 2 * pad, 24);
                write(q, line, "Space on the system's disk", t.font_size, t.ink2, .left);
                const m = self.now.disk orelse return write(q, line, "Not known", t.font_size, t.ink2, .right);
                var b: [80]u8 = undefined;
                write(q, line, ofTotal(&b, m.total - m.free, m.total), t.font_size, t.ink, .right);
                const bar = Rect.init(line.x + 200, line.y + 8, line.w - 400, 8);
                meter(q, bar, m.total - m.free, m.total);
            },
        }
    }

    fn total(self: *View, q: zui.Painter, r: Rect) void {
        const t = q.ui.theme;
        const p = self.past;
        const inks = Inks.of(t);
        var buf: [64]u8 = undefined;
        const w = r.w - pad;
        const x = r.x + pad - 1;
        write(q, Rect.init(x, r.y + 7, w, 24), "CPUs", t.font_size, t.ink2, .left);
        const counted = self.now.cpu != null;
        if (p.all.last()) |a| write(q, Rect.init(x, r.y + 33, w, 56), std.fmt.bufPrint(&buf, "{d:.0} %", .{a}) catch "", large, t.ink, .left);
        // A line that does not fit whole is left out.
        const end: i32 = r.y + r.h;
        var line = Rect.init(x, r.y + if (counted) @as(i32, 75) else 15, w, 20);
        const n = p.cpus.len;
        if (n > 0 and line.y + 40 <= end) {
            line = line.translate(0, 20);
            write(q, line, std.fmt.bufPrint(&buf, "{s}{d} {s}", .{ if (counted) "of " else "", n, if (n == 1) "CPU" else "CPUs" }) catch "", t.font_size, t.ink2, .left);
        }
        if (self.megahertz()) |m| if (line.y + 40 <= end) {
            line = line.translate(0, 20);
            write(q, line, std.fmt.bufPrint(&buf, "{d}.{d} GHz", .{ m / 1000, m / 100 % 10 }) catch "", t.font_size, t.ink2, .left);
        };
        if (p.heat.last()) |d| if (line.y + 40 <= end) {
            line = line.translate(0, 20);
            write(q, line, std.fmt.bufPrint(&buf, "{d:.0} \u{b0}C", .{d}) catch "", t.font_size, t.ink2, .left);
        };
        if (self.now.watts) |v| if (line.y + 40 <= end) {
            line = line.translate(0, 20);
            write(q, line, std.fmt.bufPrint(&buf, "{d} W", .{v}) catch "", t.font_size, t.ink2, .left);
        };
        if (self.now.queue) |k| if (line.y + 40 <= end) {
            line = line.translate(0, 20);
            write(q, line, std.fmt.bufPrint(&buf, "{d} {s}", .{ k, if (k == 1) "program waits" else "programs wait" }) catch "", t.font_size, t.ink2, .left);
        };
        if (!counted or !p.lock_wait_known or line.y + 70 > end) return;
        for ([_][]const u8{ "Busy", "Waiting for a lock" }, 0..) |text, i| {
            const l = Rect.init(x, line.y + 30 + 20 * @as(i32, @intCast(i)), w, 20);
            q.rounded(Rect.init(x, l.y + 6, 8, 8), 2, if (i == 0) inks.first else inks.second);
            write(q, Rect.init(x + 14, l.y, w - 14, 20), text, 12, t.ink2, .left);
        }
    }

    fn cpu(self: *View, q: zui.Painter, r: Rect, i: usize) void {
        const t = q.ui.theme;
        const c = &self.past.cpus[i];
        var buf: [96]u8 = undefined;
        const head: i32 = if (r.h >= 48 and r.w >= 70) 18 else 0;
        if (head > 0) {
            const l = Rect.init(r.x, r.y, r.w, head);
            var w: std.Io.Writer = .fixed(&buf);
            w.print("{d}", .{i}) catch {};
            // There is room for more on the page of processors alone.
            if (self.page == .cpus and r.w >= 230) {
                if (c.kilohertz) |k| w.print("   {d}.{d} GHz", .{ k / 1_000_000, k / 100_000 % 10 }) catch {};
                if (c.celsius) |d| w.print("   {d} \u{b0}C", .{d}) catch {};
                if (c.queue) |n| w.print("   {d} waiting", .{n}) catch {};
            }
            write(q, l, w.buffered(), 12, t.ink2, .left);
            var b: [16]u8 = undefined;
            if (c.busy.last()) |v| write(q, l, std.fmt.bufPrint(&b, "{d:.0} %", .{v}) catch "", 12, t.ink, .right);
        }
        curve(q, Rect.init(r.x, r.y + head, r.w, r.h - head), &.{ &c.busy, &c.lock_wait }, 0, 100, .part);
    }

    fn memory(self: *View, p: *zui.Painter, r: Rect) void {
        const t = p.ui.theme;
        const q = card(p, r);
        const line = Rect.init(r.x + pad, r.y + 8, r.w - 2 * pad, 24);
        write(q, line, "Memory", t.font_size, t.ink2, .left);
        const m = self.now.memory orelse return word(q, r, "Not counted by this system");
        var a: [32]u8 = undefined;
        var b: [32]u8 = undefined;
        var c_buf: [32]u8 = undefined;
        var buf: [120]u8 = undefined;
        const used = bytes(&a, m.total - m.free);
        // As large as the processors' share, if the curve still has room beside it.
        const wide: i32 = @intFromFloat(@ceil(p.ui.textWidth(.ui, large, used)));
        const beside = r.w - 2 * pad - @max(wide, 150);
        if (r.h >= 92 and beside >= 170) {
            const x = r.x + pad;
            write(q, Rect.init(x, r.y + 33, wide + 1, 56), used, large, t.ink, .left);
            const under = if (self.now.cache) |c| std.fmt.bufPrint(&buf, "of {s}, {s} cache", .{ bytes(&b, m.total), bytes(&c_buf, c) }) else std.fmt.bufPrint(&buf, "of {s}", .{bytes(&b, m.total)});
            if (r.h >= 112) write(q, Rect.init(x, r.y + 88, r.w - 2 * pad - beside, 20), under catch "", 12, t.ink2, .left);
            if (m.total > 0) scaled(q, Rect.init(r.x + r.w - beside - pad, r.y, beside + pad, r.h), -22, &.{&self.past.memory}, 0, @floatFromInt(m.total), bytes(&b, m.total), "0");
            return;
        }
        write(q, line, (if (self.now.cache) |c| std.fmt.bufPrint(&buf, "{s} used, {s} cache", .{ used, bytes(&b, c) }) else std.fmt.bufPrint(&buf, "{s} used", .{used})) catch "", t.font_size, t.ink, .right);
        if (m.total > 0) scaled(q, r, 0, &.{&self.past.memory}, 0, @floatFromInt(m.total), bytes(&b, m.total), "0");
    }

    fn heat(self: *View, p: *zui.Painter, r: Rect) void {
        const t = p.ui.theme;
        const q = card(p, r);
        const line = Rect.init(r.x + pad, r.y + 8, r.w - 2 * pad, 24);
        write(q, line, "Temperature", t.font_size, t.ink2, .left);
        if (!self.past.heat_known) return word(q, r, "No sensor is read by this system");
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        // A narrow card has room for one.
        if (line.w >= 320) if (self.now.chipset) |d| w.print("Chipset {d} \u{b0}C   ", .{d}) catch {};
        if (self.past.heat.last()) |d| w.print("Hottest CPU {d:.0} \u{b0}C", .{d}) catch {};
        write(q, line, w.buffered(), t.font_size, t.ink, .right);
        scaled(q, r, 0, &.{&self.past.heat}, 20, 100, "100 \u{b0}C", "20");
    }

    /// `why`: what is said instead of a curve. `more`: room for a line under the title.
    fn pair(self: *View, p: *zui.Painter, r: Rect, title: []const u8, what: [2][]const u8, tracks: [2]*const Track, why: ?[]const u8, more: i32) zui.Painter {
        _ = self;
        const t = p.ui.theme;
        const q = card(p, r);
        const inks = Inks.of(t);
        const line = Rect.init(r.x + pad, r.y + 8, r.w - 2 * pad, 24);
        write(q, line, title, t.font_size, t.ink2, .left);
        if (why) |x| {
            word(q, r, x);
            return q;
        }
        var right: i32 = @intCast(line.right());
        // In a narrow card the curves' colours have only their numbers.
        const words = line.w >= 320;
        var k: usize = 2;
        while (k > 0) {
            k -= 1;
            var n: [48]u8 = undefined;
            var buf: [80]u8 = undefined;
            const text = if (tracks[k].last()) |v| std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ if (words) what[k] else "", if (words) " " else "", speed(&n, v) }) catch "" else what[k];
            const w: i32 = @intFromFloat(@ceil(p.ui.textWidth(.ui, t.font_size, text)));
            write(q, Rect.init(right - w, line.y, w + 1, line.h), text, t.font_size, t.ink, .left);
            q.rounded(Rect.init(right - w - 14, line.y + 8, 8, 8), 2, if (k == 0) inks.first else inks.second);
            right -= w + 34;
        }
        var n: [48]u8 = undefined;
        const hi = plot.round(@max(1000, @max(tracks[0].most(), tracks[1].most())));
        scaled(q, r, more, &tracks, 0, hi, speed(&n, hi), "0");
        return q;
    }
};

fn ofTotal(buf: *[80]u8, used: u64, all: u64) []const u8 {
    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s} of {s}", .{ bytes(&a, used), bytes(&b, all) }) catch "";
}

fn speed(buf: *[48]u8, v: f32) []const u8 {
    var b: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/s", .{bytes(&b, @intFromFloat(std.math.clamp(v, 0, 1e18)))}) catch "";
}

fn card(p: *zui.Painter, r: Rect) zui.Painter {
    ground.fill(p.*, r, p.ui.theme.card);
    ground.border(p.*, r, p.ui.theme.rule);
    return p.clipped(r.inset(1));
}

/// In the middle, where a curve would be.
fn word(q: zui.Painter, r: Rect, text: []const u8) void {
    const t = q.ui.theme;
    const w: i32 = @intFromFloat(@ceil(q.ui.textWidth(.ui, t.font_size, text)));
    write(q, Rect.init(r.x + @divTrunc(r.w - w, 2), r.y + @divTrunc(r.h, 2) - 2, w + 1, 24), text, t.font_size, t.ink2, .left);
}

/// Curves in a card, with what the top and the bottom stand for at their left.
fn scaled(q: zui.Painter, r: Rect, more: i32, tracks: []const *const Track, lo: f32, hi: f32, top: []const u8, bottom: []const u8) void {
    const t = q.ui.theme;
    const area = Rect.init(r.x + pad + 62, r.y + 42 + more, r.w - 2 * pad - 62, r.h - 42 - 28 - more);
    if (area.h < 40) {
        // No room for a scale in words: the curve alone.
        const alone = Rect.init(r.x + pad, r.y + 36 + more, r.w - 2 * pad, r.h - 44 - more);
        if (alone.h >= 12) curve(q, alone, tracks, lo, hi, .small);
        return;
    }
    const l = Rect.init(r.x + pad, area.y - 9, 56, 18);
    write(q, l, top, 11, t.ink2, .right);
    write(q, l.translate(0, area.h), bottom, 11, t.ink2, .right);
    const below = Rect.init(area.x, area.y + area.h + 4, area.w, 18);
    write(q, below, "2 minutes ago", 11, t.ink2, .left);
    write(q, below, "now", 11, t.ink2, .right);
    curve(q, area, tracks, lo, hi, .lines);
}

/// `lines`: also at the top and in the middle.
/// `part`: the second is a part of the first, and has no line where it would only cover the first's.
const Curves = enum { part, small, lines };
fn curve(q: zui.Painter, r: Rect, tracks: []const *const Track, lo: f32, hi: f32, kind: Curves) void {
    const t = q.ui.theme;
    const lines = kind == .lines;
    if (lines) for ([_]i32{ 0, @divTrunc(r.h, 2) }) |y| q.fill(Rect.init(r.x, r.y + y, r.w, 1), t.rule);
    q.fill(Rect.init(r.x, r.y + r.h - 1, r.w, 1), t.rule);
    const inks = Inks.of(t);
    const thick: f32 = @as(f32, @floatFromInt(q.ui.scale)) * @as(f32, if (lines) 1 else 0.8);
    for (tracks, 0..) |x, i| {
        const ink = if (i == 0) inks.first else inks.second;
        plot.draw(q.canvas, q.dev(r), x, lo, hi, .{
            .line = ink,
            // A wash is a share of the whole: only where the scale begins at nought.
            .wash = if (lo == 0) zr.color.scale(ink, 36) else 0,
            .half = thick,
            .least = if (i == 0 or kind != .part) lo else lo + (hi - lo) * 3 * thick / @as(f32, @floatFromInt(@max(1, q.dev(r).h))),
        });
    }
}

const Side = enum { left, right };
fn write(q: zui.Painter, r: Rect, text: []const u8, size: f32, ink: zr.Pixel, side: Side) void {
    const x: f32 = if (side == .left) @floatFromInt(r.x) else @as(f32, @floatFromInt(r.right())) - q.ui.textWidth(.ui, size, text);
    q.clipped(r).text(x, q.ui.baseline(.ui, size, r), text, .ui, size, ink);
}

fn meter(q: zui.Painter, bar: Rect, part: u64, all: u64) void {
    if (bar.w < 8) return;
    q.rounded(bar, 4, q.ui.theme.card2);
    const w: i32 = @intCast(@as(u128, @intCast(bar.w)) * @min(part, all) / @max(1, all));
    if (part > 0) q.rounded(Rect.init(bar.x, bar.y, @max(2, w), bar.h), 4, Inks.of(q.ui.theme).first);
}

const What = rank.What;
const pick = rank.pick;
const reservedOnly = rank.reservedOnly;

/// Programs with a bar for how much each has, as far as whole lines go.
fn list(p: *zui.Painter, r: Rect, title: []const u8, all: []const Process, what: What, now: *const sample.Sample) void {
    const t = p.ui.theme;
    const q = card(p, r);
    const line = Rect.init(r.x + pad, r.y + 8, r.w - 2 * pad, 24);
    write(q, line, title, t.font_size, t.ink2, .left);
    if (what == .share and now.cpu == null) return word(q, r, "Not counted by this system");
    const reserved = what == .memory and reservedOnly(all);
    write(q, line, if (what == .share) "of one CPU" else if (reserved) "reserved" else "in use", t.font_size, t.ink2, .right);
    const fits: usize = @intCast(@max(0, @divTrunc(r.h - 40 - 8, row_h)));
    const shown = all[0..@min(all.len, fits)];
    const of = struct {
        fn of(x: Process, w: What, res: bool) u64 {
            return if (w == .share) x.share orelse 0 else if (res) x.virtual else x.resident;
        }
    }.of;
    var most: u64 = if (what == .share) 1000 else 1;
    for (shown) |x| most = @max(most, of(x, what, reserved));
    for (shown, 0..) |x, i| {
        const row = Rect.init(line.x, r.y + 40 + row_h * @as(i32, @intCast(i)), line.w, row_h);
        var safe: [names.max_shown]u8 = undefined;
        var n: [32]u8 = undefined;
        const v = of(x, what, reserved);
        const from = @divTrunc(row.w * 36, 100);
        write(q, Rect.init(row.x, row.y, from - 8, row_h), names.safe(&safe, x.name), t.font_size, t.ink, .left);
        write(q, Rect.init(row.x + row.w - 72, row.y, 72, row_h), if (what == .share) std.fmt.bufPrint(&n, "{d}.{d} %", .{ v / 10, v % 10 }) catch "" else bytes(&n, v), t.font_size, t.ink, .right);
        meter(q, Rect.init(row.x + from, row.y + 10, row.w - 84 - from, 8), v, most);
    }
}
