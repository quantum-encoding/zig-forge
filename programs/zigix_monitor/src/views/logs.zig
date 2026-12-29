//! What changed while somebody looked. Times are UTC.

const std = @import("std");
const tui = @import("zig_tui");
const theme = @import("../theme.zig");
const collect = @import("../collect.zig");

const Buffer = tui.Buffer;
const Rect = tui.Rect;
const State = @import("../state.zig").State;

const MAX_ENTRIES = 200;

const Severity = enum {
    info,
    warn,
    alert,
};

const LogEntry = struct {
    timestamp: [19]u8 = @splat(' '), // "YYYY-MM-DD HH:MM:SS"
    severity: Severity = .info,
    message: [96]u8 = @splat(0),
    message_len: usize = 0,
};

var entries: [MAX_ENTRIES]LogEntry = @splat(.{});
var count: usize = 0;
var head: usize = 0; // Next write position in ring buffer
var scroll_offset: usize = 0;

/// Of the look before.
var busy_before: f32 = 0;
var memory_before: ?f32 = null;
var errors_before: ?u64 = null;
var looks: u32 = 0;

fn addEntry(sev: Severity, msg: []const u8) void {
    var entry = &entries[head];
    entry.severity = sev;

    // Without a clock: 1970.
    const epoch_secs: u64 = collect.clock() orelse 0;
    formatEpoch(epoch_secs, &entry.timestamp);

    const len = @min(msg.len, entry.message.len);
    @memcpy(entry.message[0..len], msg[0..len]);
    entry.message_len = len;

    head = (head + 1) % MAX_ENTRIES;
    if (count < MAX_ENTRIES) count += 1;
}

/// Notes what is another than at the look before: each once, however long it lasts.
pub fn look(s: *const State) void {
    var m: [96]u8 = undefined;
    if (looks == 0) addEntry(.info, "Monitor started");
    looks +%= 1;

    const busy = s.past.all.last() orelse 0;
    if (busy > 95 and busy_before <= 95) {
        addEntry(.alert, std.fmt.bufPrint(&m, "CPUs at {d:.0} %", .{busy}) catch "");
    } else if (busy > 80 and busy_before <= 80) {
        addEntry(.warn, std.fmt.bufPrint(&m, "CPUs at {d:.0} %", .{busy}) catch "");
    }
    busy_before = busy;

    if (s.now.memory) |x| if (x.total > 0) {
        const used = @as(f32, @floatFromInt(x.total - x.free)) * 100 / @as(f32, @floatFromInt(x.total));
        const before = memory_before orelse used;
        if (used > 90 and before <= 90) addEntry(.warn, "Memory over 90 % used");
        if (memory_before == null or @abs(used - before) > 5) {
            if (memory_before != null) addEntry(.info, std.fmt.bufPrint(&m, "Memory {d:.0} % used, was {d:.0} %", .{ used, before }) catch "");
            memory_before = used;
        }
    };

    var errors: u64 = 0;
    for (s.past.cards.slice()) |*c| errors +|= c.errors;
    if (errors_before) |e| if (errors > e) addEntry(.warn, std.fmt.bufPrint(&m, "Network: {d} damaged frames more", .{errors - e}) catch "");
    errors_before = errors;
}

pub fn render(b: *Buffer, r: Rect) void {
    // The newest is the last line.
    scroll_offset = @min(scroll_offset, count -| r.height);
    const n = @min(count, r.height);
    const from = count - n - scroll_offset;
    for (0..n) |i| {
        const e = &entries[(head + MAX_ENTRIES - count + from + i) % MAX_ENTRIES];
        const y: u16 = @intCast(r.y + i);
        const word = switch (e.severity) {
            .info => "Info     ",
            .warn => "Warning  ",
            .alert => "Critical ",
        };
        const style = if (e.severity == .info) theme.text else theme.strong;
        var x = r.x + b.writeTruncated(r.x, y, r.width, &e.timestamp, theme.faint) + 1;
        x += b.writeTruncated(x, y, r.right() -| x, word, style);
        _ = b.writeTruncated(x, y, r.right() -| x, e.message[0..e.message_len], style);
    }
}

pub fn scrollUp() void {
    if (scroll_offset < count -| 1) scroll_offset += 1;
}

pub fn scrollDown() void {
    if (scroll_offset > 0) scroll_offset -= 1;
}

// Latest epoch second this formatter accepts: 9999-12-31 23:59:59 UTC.
// Anything larger (e.g. a corrupt/undefined clock value) is clamped so the
// bounded stdlib year loop cannot spin toward u64::MAX or overflow the year.
const MAX_EPOCH: u64 = 253402300799;

// UTC, by the calendar of std.time.epoch, whose loop over the years the limit above bounds.
fn formatEpoch(epoch: u64, buf: *[19]u8) void {
    const clamped: u64 = @min(epoch, MAX_EPOCH);
    const es = std.time.epoch.EpochSeconds{ .secs = clamped };
    const day_secs = es.getDaySeconds();
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    _ = std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch {};
}

// ---------------------------------------------------------------------------
// Tests. Epoch->UTC pairs are external anchors from `date -u -r <n>`.
// ---------------------------------------------------------------------------
const testing = std.testing;

test "formatEpoch matches known UTC timestamps" {
    var buf: [19]u8 = undefined;

    formatEpoch(0, &buf);
    try testing.expectEqualStrings("1970-01-01 00:00:00", &buf);

    // date -u -r 1000000000 -> 2001-09-09 01:46:40
    formatEpoch(1000000000, &buf);
    try testing.expectEqualStrings("2001-09-09 01:46:40", &buf);

    // date -u -r 1700000000 -> 2023-11-14 22:13:20
    formatEpoch(1700000000, &buf);
    try testing.expectEqualStrings("2023-11-14 22:13:20", &buf);
}

test "formatEpoch clamps out-of-range epochs instead of hanging/overflowing" {
    var buf: [19]u8 = undefined;

    // MAX_EPOCH itself -> 9999-12-31 23:59:59 (date -u -r 253402300799).
    formatEpoch(MAX_EPOCH, &buf);
    try testing.expectEqualStrings("9999-12-31 23:59:59", &buf);

    // A near-u64::MAX value (the old undefined-clock hazard) is clamped to the
    // same ceiling rather than spinning the year loop toward overflow.
    formatEpoch(std.math.maxInt(u64), &buf);
    try testing.expectEqualStrings("9999-12-31 23:59:59", &buf);
}
