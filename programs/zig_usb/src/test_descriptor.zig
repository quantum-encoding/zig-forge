//! Descriptor parsing against real devices as lsusb reads them, and against bytes no device
//! should send.

const std = @import("std");
const usb = @import("root.zig");
const d = usb.descriptor;
const testing = std.testing;

const vectors = @embedFile("descriptor_vectors");

/// Writes the parsed descriptors in the vector file's own form, one fact line at a time.
const Facts = struct {
    out: std.ArrayList(u8) = .empty,

    fn line(self: *Facts, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(testing.allocator, fmt ++ "\n", args);
    }

    fn all(self: *Facts, bytes: []const u8) !void {
        const dev = try d.Device.parse(bytes);
        const ss = dev.usb_version >= 0x300;
        try self.line("dev {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}", .{
            dev.usb_version,         dev.class,          dev.subclass,      dev.protocol,       dev.max_packet0_raw, dev.vendor, dev.product, dev.device_version,
            dev.manufacturer_string, dev.product_string, dev.serial_string, dev.configurations,
        });
        var rest = bytes[18..];
        while (rest.len > 0) {
            const c = try d.Configuration.parse(rest);
            try self.line("cfg {d} {d} {d} {d} {d} {d}", .{
                c.total_length, c.interfaces, c.value, c.string, c.attributes, @as(u16, c.max_power_raw) * (if (ss) @as(u16, 8) else 2),
            });
            var it = c.settings();
            while (try it.next()) |s| {
                const i = s.interface;
                try self.line("if {d} {d} {d} {d} {d} {d} {d}", .{ i.number, i.alternate, i.endpoint_count, i.class, i.subclass, i.protocol, i.string });
                if (i.class == 3) if (s.classDescriptor(d.Type.hid)) |raw| {
                    const h = try d.Hid.parse(raw);
                    try self.line("hid {d} {d} {d}", .{ h.version, h.country, h.report_length });
                };
                for (s.endpoints()) |e| try self.line("ep {d} {d} {d} {d} {d}", .{
                    e.address, e.attributes, e.max_packet_raw, e.interval, if (e.companion) |x| x.max_burst else 0,
                });
            }
            rest = rest[c.total_length..];
        }
    }
};

test "real devices: every field as lsusb decodes it" {
    var devices: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, vectors, '\n');
    var name: []const u8 = "";
    while (lines.next()) |l| {
        if (l[0] == 'D') name = l;
        if (l[0] != 'H') continue;
        var buf: [4096]u8 = undefined;
        const bytes = try std.fmt.hexToBytes(&buf, l[2..]);
        const start = lines.index;
        var end = start;
        while (lines.peek()) |p| {
            if (p[0] == 'D') break;
            _ = lines.next();
            end = lines.index;
        }
        var facts: Facts = .{};
        defer facts.out.deinit(testing.allocator);
        facts.all(bytes) catch |e| {
            std.debug.print("{s}\n", .{name});
            return e;
        };
        testing.expectEqualStrings(std.mem.trim(u8, vectors[start..end], "\n"), std.mem.trim(u8, facts.out.items, "\n")) catch |e| {
            std.debug.print("{s}\n", .{name});
            return e;
        };
        devices += 1;
    }
    try testing.expectEqual(109, devices);
}

const keyboard_config = [_]u8{
    9, 2, 34, 0, 1, 1, 0, 0xa0, 50, // configuration
    9, 4, 0, 0, 1, 3, 1, 1, 0, // interface
    9, 0x21, 0x10, 1, 0, 1, 0x22, 65, 0, // HID
    7, 5, 0x81, 3, 8, 0, 10, // endpoint
};

test "a configuration cut anywhere is refused" {
    _ = try d.Configuration.parse(&keyboard_config);
    for (0..keyboard_config.len) |n| {
        try testing.expect(std.meta.isError(d.Configuration.parse(keyboard_config[0..n])));
    }
}

fn expectConfig(expected: d.Error, at: usize, value: u8) !void {
    var b = keyboard_config;
    b[at] = value;
    try testing.expectError(expected, d.Configuration.parse(&b));
}

test "structure that does not hold together is refused" {
    try expectConfig(error.BadStructure, 4, 2); // two interfaces declared, one there
    try expectConfig(error.BadStructure, 4, 0);
    try expectConfig(error.BadStructure, 13, 0); // an endpoint more than declared
    try expectConfig(error.BadStructure, 13, 2); // one fewer
    try expectConfig(error.BadLength, 9, 0); // zero length would never end
    try expectConfig(error.BadLength, 9, 1);
    try expectConfig(error.BadLength, 9, 8); // interface shorter than an interface
    try expectConfig(error.Truncated, 27, 8); // endpoint past the end
    try expectConfig(error.BadLength, 2, 8); // total shorter than its own header
    try expectConfig(error.Truncated, 2, 33);
    try expectConfig(error.Truncated, 3, 1); // 290 bytes claimed, 34 sent
    try expectConfig(error.BadValue, 29, 0x80); // endpoint 0
    try expectConfig(error.BadValue, 29, 0x91); // reserved bits
    try expectConfig(error.WrongType, 1, 3);
    try expectConfig(error.BadStructure, 10, 0x0b); // endpoint before any interface
}

test "a descriptor nobody parses may not run past the end either" {
    var b = [_]u8{ 9, 2, 23, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 0, 255, 0, 0, 0, 5, 0x24, 1, 2, 3 };
    _ = try d.Configuration.parse(&b);
    b[18] = 6;
    try testing.expectError(error.Truncated, d.Configuration.parse(&b));
}

test "an endpoint address may not repeat within a setting" {
    const b = [_]u8{ 9, 2, 32, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 2, 255, 0, 0, 0, 7, 5, 0x81, 2, 64, 0, 0, 7, 5, 0x81, 2, 64, 0, 0 };
    try testing.expectError(error.BadStructure, d.Configuration.parse(&b));
}

test "wMaxPacketSize: size in bits 10..0, extra transactions in 12..11 (USB 2.0 table 9-13)" {
    const e = try d.Endpoint.parse(&.{ 7, 5, 0x81, 3, 0x00, 0x14, 4 });
    try testing.expectEqual(1024, e.maxPacket());
    try testing.expectEqual(3, e.transactions());
    try testing.expect(usb.enumeration.packetSizeAllowed(e, .high));
    try testing.expect(!usb.enumeration.packetSizeAllowed(e, .full));
}

test "a companion needs an endpoint and a burst of at most 16" {
    var b = [_]u8{ 9, 2, 31, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 1, 255, 0, 0, 0, 7, 5, 0x81, 2, 0, 4, 0, 6, 0x30, 15, 0, 0, 0 };
    const c = try d.Configuration.parse(&b);
    var it = c.settings();
    try testing.expectEqual(15, (try it.next()).?.endpoints()[0].companion.?.max_burst);
    b[27] = 16;
    try testing.expectError(error.BadValue, d.Configuration.parse(&b));
    const alone = [_]u8{ 9, 2, 24, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 0, 255, 0, 0, 0, 6, 0x30, 0, 0, 0, 0 };
    try testing.expectError(error.BadStructure, d.Configuration.parse(&alone));
}

test "bMaxPacketSize0 by speed" {
    try testing.expectEqual(8, try d.maxPacket0(8, .low));
    try testing.expectError(error.BadValue, d.maxPacket0(64, .low));
    for ([_]u8{ 8, 16, 32, 64 }) |n| try testing.expectEqual(n, try d.maxPacket0(n, .full));
    for ([_]u8{ 0, 7, 9, 128, 255 }) |n| try testing.expectError(error.BadValue, d.maxPacket0(n, .full));
    try testing.expectEqual(64, try d.maxPacket0(64, .high));
    try testing.expectError(error.BadValue, d.maxPacket0(8, .high));
    try testing.expectEqual(512, try d.maxPacket0(9, .super));
    try testing.expectError(error.BadValue, d.maxPacket0(64, .super));
}

test "strings: language, surrogates, controls, odd lengths, truncation" {
    var out: [16]u8 = undefined;
    try testing.expectEqual(0x0409, try d.firstLanguage(&.{ 4, 3, 9, 4 }));
    try testing.expectError(error.BadLength, d.firstLanguage(&.{ 2, 3 }));
    try testing.expectEqualStrings("Aé", try d.stringToUtf8(&.{ 6, 3, 'A', 0, 0xe9, 0 }, &out));
    // RFC 2781 §2.1's example, U+12345 as D808 DF45.
    try testing.expectEqualStrings("\u{12345}", try d.stringToUtf8(&.{ 6, 3, 0x08, 0xd8, 0x45, 0xdf }, &out));
    try testing.expectEqualStrings("\u{fffd}A", try d.stringToUtf8(&.{ 6, 3, 0x08, 0xd8, 'A', 0 }, &out));
    try testing.expectEqualStrings("??", try d.stringToUtf8(&.{ 6, 3, 0x1b, 0, 0x9b, 0 }, &out));
    try testing.expectError(error.BadLength, d.stringToUtf8(&.{ 5, 3, 'A', 0, 'B' }, &out));
    try testing.expectError(error.Truncated, d.stringToUtf8(&.{ 8, 3, 'A', 0 }, &out));
    var long: [255]u8 = undefined;
    for (0..127) |i| long[i * 2 ..][0..2].* = .{ 0xac, 0x20 }; // U+20AC, three bytes each
    long[0..2].* = .{ 254, 3 };
    try testing.expectEqual(15, (try d.stringToUtf8(long[0..254], &out)).len);
}

test "hub descriptors" {
    const h = try d.Hub.parse(&.{ 9, 0x29, 4, 0xe9, 0, 50, 100, 0, 0xff }, false);
    try testing.expectEqual(4, h.ports);
    try testing.expectEqual(100, h.power_good_ms);
    try testing.expectEqual(3, h.thinkTime());
    try testing.expectError(error.BadValue, d.Hub.parse(&.{ 9, 0x29, 0, 0, 0, 50, 100, 0, 0xff }, false));
    try testing.expectError(error.BadLength, d.Hub.parse(&.{ 6, 0x29, 4, 0, 0, 50, 0 }, false));
    try testing.expectError(error.WrongType, d.Hub.parse(&.{ 9, 0x29, 4, 0, 0, 50, 0, 0, 0 }, true));
    try testing.expectError(error.BadValue, d.Hub.parse(&.{ 12, 0x2a, 16, 0, 0, 50, 0, 0, 0, 0, 0, 0 }, true));
}

test "HID descriptor" {
    try testing.expectEqual(65, (try d.Hid.parse(&.{ 9, 0x21, 0x10, 1, 0, 1, 0x22, 65, 0 })).report_length);
    // A physical descriptor listed first does not hide the report descriptor.
    try testing.expectEqual(65, (try d.Hid.parse(&.{ 12, 0x21, 0x10, 1, 0, 2, 0x23, 9, 0, 0x22, 65, 0 })).report_length);
    try testing.expectError(error.Truncated, d.Hid.parse(&.{ 9, 0x21, 0x10, 1, 0, 2, 0x23, 9, 0 }));
    try testing.expectError(error.BadStructure, d.Hid.parse(&.{ 9, 0x21, 0x10, 1, 0, 1, 0x23, 9, 0 }));
    try testing.expectError(error.BadValue, d.Hid.parse(&.{ 9, 0x21, 0x10, 1, 0, 0, 0x22, 9, 0 }));
}

test "binary object store" {
    const b = [_]u8{ 5, 15, 22, 0, 2, 7, 16, 2, 2, 0, 0, 0, 10, 16, 3, 2, 8, 0, 1, 0, 0, 0 };
    const bos = try d.Bos.parse(&b);
    try testing.expectEqual(10, bos.capability(3).?.len);
    try testing.expectEqual(null, bos.capability(10));
    for (0..b.len) |n| try testing.expect(std.meta.isError(d.Bos.parse(b[0..n])));
    var wrong = b;
    wrong[4] = 3;
    try testing.expectError(error.BadStructure, d.Bos.parse(&wrong));
}

fn parseAll(bytes: []const u8) void {
    _ = d.Device.parse(bytes) catch {};
    _ = d.Bos.parse(bytes) catch {};
    _ = d.Hub.parse(bytes, false) catch {};
    _ = d.Hub.parse(bytes, true) catch {};
    _ = d.Hid.parse(bytes) catch {};
    var out: [40]u8 = undefined;
    if (d.stringToUtf8(bytes, &out)) |s| std.debug.assert(std.unicode.utf8ValidateSlice(s)) else |_| {}
    const c = d.Configuration.parse(bytes) catch return;
    var it = c.settings();
    while (it.next() catch @panic("parse accepted what the walk refuses")) |s| {
        std.debug.assert(s.endpoints().len == s.interface.endpoint_count);
        _ = s.classDescriptor(d.Type.hid);
    }
    for (std.enums.values(usb.hcd.Speed)) |speed| {
        var binds: [usb.enumeration.max_binds]usb.enumeration.Bind = undefined;
        for (usb.enumeration.plan(c, speed, true, &binds)) |b| {
            std.debug.assert(usb.enumeration.packetSizeAllowed(b.in, speed));
            if (b.out) |e| std.debug.assert(usb.enumeration.packetSizeAllowed(e, speed));
            if (b.notify) |e| std.debug.assert(usb.enumeration.packetSizeAllowed(e, speed));
        }
    }
}

test "hostile: mutated real configurations never crash the parsers" {
    var prng: std.Random.DefaultPrng = .init(0x7573_6221);
    const r = prng.random();
    var corpus: std.ArrayList([]const u8) = .empty;
    defer corpus.deinit(testing.allocator);
    var lines = std.mem.tokenizeScalar(u8, vectors, '\n');
    while (lines.next()) |l| if (l[0] == 'H') try corpus.append(testing.allocator, l[2..]);
    var parsed: usize = 0;
    for (0..60_000) |_| {
        var buf: [4096]u8 = undefined;
        const whole = try std.fmt.hexToBytes(&buf, corpus.items[r.uintLessThan(usize, corpus.items.len)]);
        var b = whole[18..];
        for (0..r.uintLessThan(usize, 4)) |_| b[r.uintLessThan(usize, b.len)] = switch (r.uintLessThan(u8, 3)) {
            0 => r.int(u8),
            1 => 0,
            else => 255,
        };
        if (r.boolean()) b = b[0..r.uintAtMost(usize, b.len)];
        if (d.Configuration.parse(b)) |_| parsed += 1 else |_| {}
        parseAll(b);
    }
    // Enough survive to reach the code behind the checks.
    try testing.expect(parsed > 5_000);
}

test "fuzz: descriptors" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [512]u8 = undefined;
            parseAll(buf[0..smith.slice(&buf)]);
        }
    }.one, .{});
}

test "a name cannot steer the terminal or the reader" {
    // U+202E turns the text round, U+200B hides, U+2028 breaks the line.
    const b = [_]u8{ 14, 3, 'a', 0, 0x2e, 0x20, 0x0b, 0x20, 0x28, 0x20, 0xff, 0xfe, 'b', 0 };
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("a????b", try d.stringToUtf8(&b, &buf));
}
