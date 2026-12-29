//! Curves out of the eight block elements, a column for each second, the newest at the right.

const std = @import("std");
const tui = @import("zig_tui");
const data = @import("zmonitor_data");
const theme = @import("theme.zig");
const Buffer = tui.Buffer;
const Rect = tui.Rect;
const Style = tui.Style;
const Track = data.Track;

pub const Curve = struct { track: *const Track, ink: tui.Color };

/// How many eighths of a row high; null: not known.
fn exact(v: f32, lo: f32, hi: f32, rows: u16) ?u32 {
    if (std.math.isNan(v)) return null;
    const all: f32 = @floatFromInt(@as(u32, rows) * 8);
    return @intFromFloat(@round(std.math.clamp((v - lo) / (hi - lo), 0, 1) * all));
}
fn level(v: f32, lo: f32, hi: f32, rows: u16) ?u32 {
    const n = exact(v, lo, hi, rows) orelse return null;
    // A little is not nothing.
    return if (n == 0 and v > lo) 1 else n;
}

fn block(eighths: u32) u21 {
    return if (eighths == 0) ' ' else 0x2580 + @as(u21, @intCast(eighths));
}

/// `over` is drawn upon `under`. Nought is a faint line at the bottom, not known is nothing at all.
/// What of `over` is too low to be seen is left out: as the lowest step it would cover all that a
/// little of `under` has, and look like the whole of it.
pub fn chart(b: *Buffer, r: Rect, under: Curve, over: ?Curve, lo: f32, hi: f32) void {
    if (r.height == 0) return;
    const w: usize = @min(r.width, Track.size);
    for (0..w) |c| {
        const i = Track.size - w + c;
        const x: u16 = @intCast(r.x + (r.width - w) + c);
        const p = level(under.track.at(i), lo, hi, r.height);
        const q = if (over) |o| exact(o.track.at(i), lo, hi, r.height) else null;
        if (p == null and q == null) continue;
        for (0..r.height) |k| {
            const below: u32 = @intCast((r.height - 1 - k) * 8);
            const a = @min((p orelse 0) -| below, 8);
            const z = @min((q orelse 0) -| below, 8);
            const y: u16 = @intCast(r.y + k);
            if (a == 0 and z == 0) {
                if (below == 0) b.setChar(x, y, block(1), theme.faint);
            } else if (z == 0) {
                b.setChar(x, y, block(a), .{ .fg = under.ink });
            } else {
                // One cell has two colours: the lower area's top edge is the one that is kept.
                const behind: tui.Color = if (a > z and a >= 4) under.ink else .default;
                b.setChar(x, y, block(z), .{ .fg = over.?.ink, .bg = behind });
            }
        }
    }
}

/// A line as long as `part` in `all`, to half a column. A little is not nothing.
pub fn bar(b: *Buffer, x: u16, y: u16, w: u16, part: u64, all: u64) void {
    const n: usize = @intCast(@as(u128, w) * 2 * @min(part, all) / @max(1, all));
    const halves = if (n == 0 and part > 0) 1 else n;
    for (0..(halves + 1) / 2) |i| b.setChar(@intCast(x + i), y, if (i * 2 + 1 < halves) 0x2501 else 0x2578, .{ .fg = theme.first });
}

pub fn write(b: *Buffer, x: u16, y: u16, w: u16, s: []const u8, style: Style) u16 {
    return b.writeTruncated(x, y, w, s, style);
}

/// Left out if it does not fit whole. Returns the room that is left.
pub fn right(b: *Buffer, x: u16, y: u16, w: u16, s: []const u8, style: Style) u16 {
    const n = tui.stringWidth(s);
    if (n > w) return w;
    _ = b.writeStr(@intCast(x + w - n), y, s, style);
    return @intCast(w - n);
}

const testing = std.testing;

test "a line of nothing, a little, half and more than all" {
    var b = try Buffer.init(testing.allocator, 5, 4);
    defer b.deinit();
    b.clearStyle(.{});
    for ([_]u64{ 0, 1, 500, 2000 }, 0..) |v, y| bar(&b, 0, @intCast(y), 5, v, 1000);
    for ([_][]const u8{ "     ", "\u{2578}    ", "\u{2501}\u{2501}\u{2578}  ", "\u{2501}\u{2501}\u{2501}\u{2501}\u{2501}" }, 0..) |t, y| try expectRow(&b, @intCast(y), t);
}

fn expectRow(b: *const Buffer, y: u16, want: []const u8) !void {
    var it = std.unicode.Utf8Iterator{ .bytes = want, .i = 0 };
    var x: u16 = 0;
    while (it.nextCodepoint()) |cp| : (x += 1) try testing.expectEqual(cp, b.get(x, y).?.char);
}

test "a curve: nought, a little, half, all, unknown" {
    var b = try Buffer.init(testing.allocator, 7, 2);
    defer b.deinit();
    b.clearStyle(.{});
    var t: Track = .{};
    for ([_]?f32{ 0, 0.1, 25, 50, 100, null }) |v| t.push(v);
    chart(&b, .init(0, 0, 7, 2), .{ .track = &t, .ink = theme.first }, null, 0, 100);
    try expectRow(&b, 0, "     \u{2588} ");
    try expectRow(&b, 1, " \u{2581}\u{2581}\u{2584}\u{2588}\u{2588} ");
    // Nought and a little look alike but for their colour.
    try testing.expect(b.get(1, 1).?.style.fg.eql(theme.faint.fg) and b.get(2, 1).?.style.fg.eql(theme.first));
}

test "a little of the second does not cover a little of the first" {
    var b = try Buffer.init(testing.allocator, 2, 2);
    defer b.deinit();
    b.clearStyle(.{});
    var t: Track = .{};
    var o: Track = .{};
    for ([_]f32{ 2, 0 }, [_]f32{ 0.1, 0 }) |v, w| {
        t.push(v);
        o.push(w);
    }
    chart(&b, .init(0, 0, 2, 2), .{ .track = &t, .ink = theme.first }, .{ .track = &o, .ink = theme.second }, 0, 100);
    try expectRow(&b, 1, "\u{2581}\u{2581}");
    try testing.expect(b.get(0, 1).?.style.fg.eql(theme.first) and b.get(1, 1).?.style.fg.eql(theme.faint.fg));
}

test "one area upon another" {
    var b = try Buffer.init(testing.allocator, 2, 1);
    defer b.deinit();
    b.clearStyle(.{});
    var t: Track = .{};
    var o: Track = .{};
    for ([_]f32{ 100, 25 }, [_]f32{ 25, 50 }) |v, w| {
        t.push(v);
        o.push(w);
    }
    chart(&b, .init(0, 0, 2, 1), .{ .track = &t, .ink = theme.first }, .{ .track = &o, .ink = theme.second }, 0, 100);
    const x = b.get(0, 0).?;
    try testing.expect(x.char == 0x2582 and x.style.fg.eql(theme.second) and x.style.bg.eql(theme.first));
    const y = b.get(1, 0).?;
    try testing.expect(y.char == 0x2584 and y.style.fg.eql(theme.second) and y.style.bg.eql(.default));
}
