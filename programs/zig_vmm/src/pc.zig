//! The rest of a PC that a guest expects: the clock chip, the keyboard controller's reset
//! line, and the power management registers the ACPI tables name.

const std = @import("std");

pub const pm_base = 0x600;
pub const pm_control = pm_base + 4;
pub const pm_timer = pm_base + 8;
pub const reset_port = 0xcf9;
pub const reset_value = 6;
/// SLP_TYP of S5 in the DSDT.
pub const s5 = 5;

pub const Power = enum { off, reset };

/// The MC146818's registers. Read only: the guest cannot set the host's clock.
pub const Clock = struct {
    index: u8 = 0,

    pub fn read(c: *const Clock, unix_seconds: u64) u8 {
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = @min(unix_seconds, 253402300799) };
        const day = epoch.getEpochDay();
        const time = epoch.getDaySeconds();
        const year = day.calculateYearDay();
        const month = year.calculateMonthDay();
        return switch (c.index) {
            0x00 => bcd(time.getSecondsIntoMinute()),
            0x02 => bcd(time.getMinutesIntoHour()),
            0x04 => bcd(time.getHoursIntoDay()),
            0x06 => @intCast((day.day + 4) % 7 + 1), // Sunday is 1; the epoch was a Thursday
            0x07 => bcd(@as(u32, month.day_index) + 1),
            0x08 => bcd(month.month.numeric()),
            0x09 => bcd(year.year % 100),
            0x32 => bcd(year.year / 100),
            0x0a => 0x26, // the usual divider and rate; no update under way
            0x0b => 0x02, // 24 hours, BCD
            0x0d => 0x80, // the battery is good
            else => 0,
        };
    }

    fn bcd(v: u32) u8 {
        return @intCast(v / 10 << 4 | v % 10);
    }
};

/// The registers of power management: PM1a status, enable and control, and the timer.
pub const Pm = struct {
    enable: u16 = 0,
    control: u16 = 1, // SCI_EN: ACPI is always on

    pub fn read(p: *const Pm, port: u16, nanoseconds: u64) u32 {
        return switch (port) {
            pm_base + 2 => p.enable,
            pm_control => p.control,
            // 3.579545 MHz, 32 bits.
            pm_timer => @truncate(@as(u128, nanoseconds) * 3579545 / 1_000_000_000),
            else => 0,
        };
    }

    pub fn write(p: *Pm, port: u16, v: u16) ?Power {
        switch (port) {
            pm_base + 2 => p.enable = v,
            pm_control => {
                p.control = (v & 0x1c00) | 1;
                if (v & 1 << 13 != 0 and v >> 10 & 7 == s5) return .off;
            },
            else => {},
        }
        return null;
    }
};

const testing = std.testing;

test "the clock chip tells the date in BCD" {
    // `date -u -d @1798219805`: Fri Dec 25 17:30:05 UTC 2026
    const expected = [_][2]u8{
        .{ 0, 0x05 }, .{ 2, 0x30 }, .{ 4, 0x17 }, .{ 6, 6 }, .{ 7, 0x25 }, .{ 8, 0x12 }, .{ 9, 0x26 }, .{ 0x32, 0x20 },
    };
    for (expected) |e| try testing.expectEqual(e[1], (Clock{ .index = e[0] }).read(1798219805));
    _ = (Clock{ .index = 9 }).read(std.math.maxInt(u64));
}

test "only S5 with SLP_EN switches off" {
    var p: Pm = .{};
    try testing.expectEqual(null, p.write(pm_control, s5 << 10));
    try testing.expectEqual(null, p.write(pm_control, 1 << 13 | 1 << 10));
    try testing.expectEqual(Power.off, p.write(pm_control, 1 << 13 | s5 << 10).?);
    try testing.expectEqual(@as(u32, 3579545), p.read(pm_timer, 1_000_000_000));
    _ = p.read(pm_timer, std.math.maxInt(u64));
}
