const std = @import("std");
const s = @import("zsettings_ui");
const testing = std.testing;
const expect = testing.expect;
const eq = testing.expectEqualStrings;

test "version: number and machine, and nothing from another text" {
    const v = s.info.version("Zigix version 0.10.0 (x86_64) #1 SMP DEBUG\n").?;
    try eq("0.10.0", v.number);
    try eq("x86_64", v.machine);
    for ([_][]const u8{ "", "Zigix", "Zigix version", "Zigix version 1", "Zigix version 1 ()", "Zigix version 1 x86", "a b c (d)" }) |t| try expect(s.info.version(t) == null);
}

test "processors: counted, and called as the first is" {
    // /proc/cpuinfo of Linux 6.12 on an AMD EPYC, cut to some of its lines.
    const amd = "processor\t: 0\nvendor_id\t: AuthenticAMD\ncpu family\t: 25\nmodel\t\t: 1\nmodel name\t: AMD EPYC 7B13\nflags\t\t: fpu vme\n\nprocessor\t: 1\nmodel name\t: AMD EPYC 7B13\n\n";
    const p = s.info.processors(amd);
    try eq("AMD EPYC 7B13", p.model.?);
    try expect(p.count == 2);
    const none = s.info.processors("processor\t: 0\nCPU part\t: 0xd4f\n");
    try expect(none.model == null and none.count == 1);
    try expect(s.info.processors("").count == 0);
}

test "mounts: disks alone, each once, with the folder's name as it is" {
    // Linux writes a blank as \040, a tab \011, a line's end \012 and a backslash \134 (proc_pid_mounts(5)).
    const text =
        \\/dev/nvme0n1p2 / ext4 rw,relatime 0 0
        \\proc /proc proc rw,nosuid 0 0
        \\tmpfs /tmp tmpfs rw 0 0
        \\/dev/sda1 /media/My\040Disk\134\012x vfat rw 0 0
        \\/dev/nvme0n1p2 /srv ext4 rw 0 0
        \\broken
        \\/dev/sdb1
        \\/dev/sdc1 /odd\9 ext2 rw 0 0
    ;
    var it: s.info.Mounts = .{ .text = text };
    var b: [64]u8 = undefined;
    const a = it.next(&b).?;
    try eq("/", a.folder);
    try eq("ext4", a.kind);
    try eq("/media/My Disk\\\nx", it.next(&b).?.folder);
    try eq("/odd\\9", it.next(&b).?.folder);
    try expect(it.next(&b) == null);
    // A name longer than there is room for is left out, not cut to another's.
    var small: [4]u8 = undefined;
    it = .{ .text = text };
    try eq("/", it.next(&small).?.folder);
    try expect(it.next(&small) == null);
}

test "settings: read, and set without touching what else is there" {
    const Case = struct { []const u8, s.prefs.Clock };
    for ([_]Case{
        .{ "", .h24 },
        .{ "clock = 12h", .h12 },
        .{ "clock=12h\r\n", .h12 },
        .{ "  clock\t=  12h  # mine", .h12 },
        .{ "clock = 12h\nclock = 24h\n", .h24 },
        .{ "clock = noon", .h24 },
        .{ "clock", .h24 },
        .{ "# clock = 12h", .h24 },
        .{ "my clock = 12h", .h24 },
        .{ "clocks = 12h", .h24 },
        .{ "\x00\xff=\n==\n", .h24 },
    }) |c| try testing.expectEqual(c[1], s.prefs.clock(c[0]));
    // As zchime reads it.
    for ([_][]const u8{ "", "plug-sounds = yes", "plug-sounds = no\nplug-sounds = yes" }) |t| try expect(s.prefs.plugSounds(t));
    for ([_][]const u8{ "plug-sounds = no", "plug-sounds = off", "plug-sounds =" }) |t| try expect(!s.prefs.plugSounds(t));

    const Change = struct { []const u8, []const u8 };
    for ([_]Change{
        .{ "", "clock = 12h\n" },
        .{ "clock = 24h\n", "clock = 12h\n" },
        .{ "clock = 24h", "clock = 12h\n" },
        .{ "# mine\nplug-sounds = no\n\nclock = 24h # as at work\nlast = 1\nclock = 24h", "# mine\nplug-sounds = no\n\nclock = 12h # as at work\nlast = 1\n" },
    }) |c| {
        const got = try s.prefs.with(testing.allocator, c[0], .clock, "12h");
        defer testing.allocator.free(got);
        try eq(c[1], got);
        const again = try s.prefs.with(testing.allocator, got, .clock, "12h");
        defer testing.allocator.free(again);
        try eq(got, again);
    }
}

test "the time of day, in 24 hours and in 12" {
    const Case = struct { u32, []const u8, []const u8 };
    for ([_]Case{
        .{ 0, "00:00", "12:00 AM" },
        .{ 59 * 60 + 59, "00:59", "12:59 AM" },
        .{ 3600, "01:00", "1:00 AM" },
        .{ 12 * 3600 - 1, "11:59", "11:59 AM" },
        .{ 12 * 3600, "12:00", "12:00 PM" },
        .{ 13 * 3600 + 5 * 60, "13:05", "1:05 PM" },
        .{ 86399, "23:59", "11:59 PM" },
    }) |c| {
        var b: [8]u8 = undefined;
        try eq(c[1], s.prefs.time(&b, .h24, c[0]));
        try eq(c[2], s.prefs.time(&b, .h12, c[0]));
    }
}

test "a scale leaves room on the screen, whatever is asked for" {
    const Case = struct { u8, u32, u32, u8 };
    for ([_]Case{
        .{ 3, 3840, 2160, 3 }, .{ 3, 1920, 1200, 3 }, .{ 3, 1920, 1080, 2 }, .{ 3, 1280, 800, 2 }, .{ 2, 1279, 800, 1 },
        .{ 2, 1280, 799, 1 },  .{ 1, 320, 200, 1 },   .{ 3, 0, 0, 1 },
    }) |c| try testing.expectEqual(c[3], s.prefs.fitting(c[0], c[1], c[2]));
}

test "network: the gateway, the name server and the mask, as Linux writes them" {
    const head = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n";
    // 10.0.2.2, after the network's own row, which has no gateway.
    try testing.expectEqual(s.info.Address{ 10, 0, 2, 2 }, s.info.gateway(head ++ "eth0\t0002000A\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\neth0\t00000000\t0202000A\t0003\t0\t0\t100\t00000000\t0\t0\t0\n").?);
    for ([_][]const u8{ "", head, "eth0\t00000000\t00000000\t0001\n", "eth0\t00000000\t0202000A\t0002\n", "eth0\t0000A8C0\t0202000A\t0003\n", "eth0\t00000000\t2\t0003\n", "eth0\t00000000\n" }) |t| try testing.expectEqual(null, s.info.gateway(t));
    try eq("9.9.9.9", s.info.nameServer("# nameserver 1.1.1.1\nsearch x\nnameserver\nnameserver\t9.9.9.9\nnameserver 8.8.8.8\n").?);
    for ([_][]const u8{ "", "nameserver", "nameservers 1.1.1.1" }) |t| try testing.expectEqual(null, s.info.nameServer(t));
    try expect(s.info.prefix(.{ 255, 255, 255, 0 }) == 24 and s.info.prefix(.{ 0, 0, 0, 0 }) == 0 and s.info.prefix(.{ 255, 255, 255, 255 }) == 32);
    try expect(s.info.prefix(.{ 255, 0, 255, 0 }) == null and s.info.prefix(.{ 0, 255, 0, 0 }) == null);
}

test "the display's size, only where the desktop is on the console's display" {
    const size = s.info.screen("gpu0 firmware\nconsole 1920x1080 pitch 7680 xrgb8888\n").?;
    try expect(size.width == 1920 and size.height == 1080);
    for ([_][]const u8{ "", "gpu0 firmware\nconsole none\n", "gpu0 virtio\nconsole 1024x768 pitch 4096 xrgb8888\n", "gpu0 firmware\nconsole 1920x\n", "gpu0 firmware\nconsole 0x1080\n", "gpu0 firmware\nconsole 1x2x3\n" }) |t| try expect(s.info.screen(t) == null);
}
