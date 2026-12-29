//! The core over a scripted controller: enumeration, hubs, and what happens when devices or the
//! controller do not play along.

const std = @import("std");
const usb = @import("root.zig");
const sim = @import("testing/sim.zig");
const bench = @import("testing/bench.zig");
const Bench = bench.Bench;
const testing = std.testing;

test "a keyboard: requests in the order USB asks for" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var kb = bench.keyboard();
    b.hc.plug(1, kb.device());
    b.run(90);
    try testing.expectEqual(0, b.hc.ports[1].resets); // still debouncing
    b.run(200);
    try b.log.expect("+ 413c:2107 port 1 route 0 low Quiet Key\n");
    const expected = [_][5]u16{
        .{ 0x80, 6, 0x0100, 0, 8 },
        .{ 0x80, 6, 0x0100, 0, 18 },
        .{ 0x80, 6, 0x0200, 0, 9 },
        .{ 0x80, 6, 0x0200, 0, 34 },
        .{ 0x80, 6, 0x0300, 0, 255 },
        .{ 0x80, 6, 0x0302, 0x0409, 255 },
        .{ 0x00, 9, 1, 0, 0 },
        .{ 0x81, 6, 0x2200, 0, 63 },
        .{ 0x21, 11, 1, 0, 0 },
        .{ 0x21, 10, 0, 0, 0 },
    };
    for (expected, b.hc.log.items) |e, s| {
        try testing.expectEqual(e, [5]u16{ s.request_type, s.request, s.value, s.index, s.length });
    }
    try testing.expectEqual(expected.len, b.hc.log.items.len);
}

test "full speed: endpoint 0 takes the size the device gives" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const dev = sim.deviceDescriptor(0x200, 0, 32, 1, 2, 0);
    var kb = bench.keyboard();
    kb.std_.device = &dev;
    kb.speed = .full;
    b.hc.plug(1, kb.device());
    b.run(300);
    try b.log.expect("+ 0001:0002 port 1 route 0 full\n");
    try testing.expectEqual(32, b.hc.slots[0].max_packet0);
}

test "unplug and plug again" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var kb = bench.keyboard();
    for (0..3) |_| {
        b.hc.plug(1, kb.device());
        b.run(300);
        kb.push(&.{ 0, 0, 4, 0, 0, 0, 0, 0 });
        b.run(5);
        // The key held when it is pulled out comes up.
        b.hc.plug(1, null);
        b.run(5);
        try b.log.expect("+ 413c:2107 port 1 route 0 low Quiet Key\nkey 70004 down\nkey 70004 up\n-\n");
    }
    try testing.expectEqual(1, b.platform.blocks.items.len); // only the enumeration buffer
}

test "a device swapped between two looks at the port is a new device" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var kb = bench.keyboard();
    var ms = bench.mouse();
    b.hc.plug(1, kb.device());
    b.run(300);
    b.hc.plug(1, ms.device());
    b.run(300);
    try b.log.expect("+ 413c:2107 port 1 route 0 low Quiet Key\n-\n+ 093a:2510 port 1 route 0 low\n");
}

test "swapped on a SuperSpeed port, which is enabled again before anyone looks" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var first = bench.superHub();
    var second = bench.superHub();
    b.hc.plug(1, first.device());
    b.run(1000);
    b.hc.plug(1, second.device());
    b.run(1000);
    try b.log.expect("+ 174c:3074 port 1 route 0 super\n-\n+ 174c:3074 port 1 route 0 super\n");
    try testing.expect(second.ports[1].powered);
}

test "hubs five deep, and what hangs below each when one is pulled" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var hubs: [6]sim.Hub = @splat(bench.hub());
    var kb = bench.keyboard();
    for (0..5) |i| hubs[i].plug(2, hubs[i + 1].device());
    hubs[4].ports[2] = .{};
    hubs[4].plug(3, kb.device());
    b.hc.plug(1, hubs[0].device());
    b.run(4000);
    try b.log.expect(
        \\+ 05e3:0608 port 1 route 0 high
        \\+ 05e3:0608 port 1 route 2 high
        \\+ 05e3:0608 port 1 route 22 high
        \\+ 05e3:0608 port 1 route 222 high
        \\+ 05e3:0608 port 1 route 2222 high
        \\+ 413c:2107 port 1 route 32222 low Quiet Key
        \\
    );
    // The low-speed keyboard is translated for by the hub it hangs from.
    try testing.expectEqual(4, b.hc.slots[5].params.tt.?.hub);
    try testing.expectEqual(3, b.hc.slots[5].params.tt.?.port);
    try testing.expectEqual(4, b.hc.slots[0].hub.?.ports);
    try testing.expectEqual(1, b.hc.slots[0].hub.?.think_time);
    // Pull the third hub out of the second.
    hubs[1].plug(2, null);
    b.run(100);
    try b.log.expect("-\n-\n-\n-\n");
    b.hc.plug(1, null);
    b.run(10);
    try b.log.expect("-\n-\n");
    try testing.expectEqual(1, b.platform.blocks.items.len);
}

test "a full-speed hub below a high-speed one shares its translator" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var top = bench.hub();
    var low = bench.hub();
    low.speed = .full;
    var kb = bench.keyboard();
    low.plug(1, kb.device());
    top.plug(4, low.device());
    b.hc.plug(2, top.device());
    b.run(1500);
    try testing.expectEqual(0, b.hc.slots[2].params.tt.?.hub);
    try testing.expectEqual(4, b.hc.slots[2].params.tt.?.port);
    try testing.expectEqual(0x14, b.hc.slots[2].params.route);
}

test "SuperSpeed hub: depth, and ports that need no reset" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var top = bench.superHub();
    var below = bench.superHub();
    top.plug(1, below.device());
    b.hc.plug(1, top.device());
    b.run(1500);
    try b.log.expect("+ 174c:3074 port 1 route 0 super\n+ 174c:3074 port 1 route 1 super\n");
    try testing.expectEqual(0, top.depth.?);
    try testing.expectEqual(1, below.depth.?);
    try testing.expectEqual(0, b.hc.ports[1].resets);
    try testing.expectEqual(0, top.ports[1].resets);
}

test "a sixth hub in a row is attached but not driven" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var hubs: [7]sim.Hub = @splat(bench.hub());
    for (0..6) |i| hubs[i].plug(1, hubs[i + 1].device());
    b.hc.plug(1, hubs[0].device());
    b.run(5000);
    try testing.expectEqual(6, std.mem.count(u8, b.log.text.items, "+ 05e3"));
    try testing.expect(!hubs[5].ports[1].powered);
}

test "a port whose reset fails is tried again, then left alone" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var kb = bench.keyboard();
    b.hc.failing_resets = 2;
    b.hc.plug(1, kb.device());
    b.run(1000);
    try b.log.expect("+ 413c:2107 port 1 route 0 low Quiet Key\n");
    b.hc.plug(1, null);
    b.run(10);
    b.log.text.clearRetainingCapacity();
    b.hc.failing_resets = 100;
    b.hc.ports[1].resets = 0;
    b.hc.plug(1, kb.device());
    b.run(5000);
    try testing.expectEqual(usb.port.max_tries, b.hc.ports[1].resets);
    // Plugging something in starts afresh.
    b.hc.failing_resets = 0;
    b.hc.plug(1, null);
    b.run(10);
    b.hc.plug(1, kb.device());
    b.run(300);
    try b.log.expect("+ 413c:2107 port 1 route 0 low Quiet Key\n");
}

test "the same through a hub" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var h = bench.hub();
    var kb = bench.keyboard();
    h.failing_resets = 2;
    h.plug(3, kb.device());
    b.hc.plug(1, h.device());
    b.run(1500);
    try b.log.expect("+ 05e3:0608 port 1 route 0 high\n+ 413c:2107 port 1 route 3 low Quiet Key\n");
    try testing.expectEqual(3, h.ports[3].resets);
}

test "one dead device does not hold up the others" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var dead = Silent{};
    var kb = bench.keyboard();
    b.hc.plug(1, dead.device());
    b.hc.plug(2, kb.device());
    b.run(12_000);
    try b.log.expect(
        \\refused port 1 route 0: no_response
        \\+ 413c:2107 port 2 route 0 low Quiet Key
        \\refused port 1 route 0: no_response
        \\refused port 1 route 0: no_response
        \\
    );
}

/// Never answers anything.
const Silent = struct {
    fn device(self: *Silent) sim.Device {
        return .{ .ctx = self, .speed = .full, .vtable = &.{ .control = control, .in = in, .out = out } };
    }
    fn control(_: *anyopaque, _: usb.hcd.Setup, _: []u8) sim.Reply {
        return .nak;
    }
    fn in(_: *anyopaque, _: u8, _: []u8) sim.Reply {
        return .nak;
    }
    fn out(_: *anyopaque, _: u8, _: []const u8) sim.Reply {
        return .nak;
    }
};

fn refusal(device: *const [18]u8, config: []const u8, why: []const u8) !void {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var kb = bench.keyboard();
    kb.std_.device = device;
    kb.std_.configurations = &.{config};
    b.hc.plug(1, kb.device());
    b.run(300);
    var line = std.mem.splitScalar(u8, b.log.text.items, '\n');
    try testing.expectEqualStrings(why, line.first());
}

test "devices that describe themselves impossibly" {
    var dev = bench.keyboard_device;
    dev[7] = 0;
    try refusal(&dev, &bench.keyboard_config, "refused port 1 route 0: bad_device_descriptor");
    dev = bench.keyboard_device;
    dev[17] = 0;
    try refusal(&dev, &bench.keyboard_config, "refused port 1 route 0: bad_device_descriptor");
    // A configuration nobody can use leaves the device attached and idle.
    var config = bench.keyboard_config;
    config[4] = 9;
    try refusal(&bench.keyboard_device, &config, "+ 413c:2107 port 1 route 0 low Quiet Key (no driver)");
    config = bench.keyboard_config;
    config[2..4].* = .{ 0xff, 0xff }; // 65535 bytes
    try refusal(&bench.keyboard_device, &config, "+ 413c:2107 port 1 route 0 low Quiet Key (no driver)");
    config = bench.keyboard_config;
    config[31] = 9; // more than a low-speed endpoint can carry
    try refusal(&bench.keyboard_device, &config, "+ 413c:2107 port 1 route 0 low Quiet Key (no driver)");
}

test "the configuration with something to drive is chosen" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var dev = bench.keyboard_device;
    dev[17] = 2;
    const vendor = [_]u8{ 9, 2, 18, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 0, 255, 0, 0, 0 };
    var second = bench.keyboard_config;
    second[5] = 7;
    var kb = bench.keyboard();
    kb.std_.device = &dev;
    kb.std_.configurations = &.{ &vendor, &second };
    b.hc.plug(1, kb.device());
    b.run(300);
    try b.log.expect("+ 413c:2107 port 1 route 0 low Quiet Key\n");
    try testing.expectEqual(7, kb.std_.configured);
}

test "a hub that goes quiet is reset, and its devices come back" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var h = bench.hub();
    var kb = bench.keyboard();
    h.plug(3, kb.device());
    b.hc.plug(1, h.device());
    b.run(1500);
    b.log.text.clearRetainingCapacity();
    h.silent = 5;
    h.ports[1].change = 0x10; // something to ask about
    b.run(3000);
    try b.log.expect("-\n-\n+ 05e3:0608 port 1 route 0 high\n+ 413c:2107 port 1 route 3 low Quiet Key\n");
}

test "a flood of events does not keep poll from ending" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var kb = bench.keyboard();
    b.hc.plug(1, kb.device());
    b.run(500);
    for (0..1000) |_| try b.hc.events.append(testing.allocator, .{ .port = 2 });
    // Looking at the clock is what takes time here: ten events or so are taken.
    b.platform.reading_takes = 50_000;
    var polls: usize = 0;
    while (b.hc.events.items.len != 0) : (polls += 1) {
        const from = b.platform.now;
        const next = b.host.poll();
        try testing.expect(b.platform.now - from < 1_000_000);
        // The rest is asked for at once.
        if (b.hc.events.items.len != 0) try testing.expect(next.? <= b.platform.now);
    }
    try testing.expect(polls > 50);
}

test "a dead controller is restarted and everything found again" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var h = bench.hub();
    var kb = bench.keyboard();
    h.plug(3, kb.device());
    b.hc.plug(1, h.device());
    b.run(1500);
    b.log.text.clearRetainingCapacity();
    b.hc.die();
    b.run(1500);
    try b.log.expect("-\n-\nrestarted\n+ 05e3:0608 port 1 route 0 high\n+ 413c:2107 port 1 route 3 low Quiet Key\n");
    // Dying at any moment of enumeration is no different.
    for (0..40) |i| {
        b.hc.plug(1, null);
        b.run(20);
        b.hc.plug(1, h.device());
        b.run(100 + i * 11);
        b.hc.die();
        b.host.restarts = 0;
        b.run(1500);
        try testing.expect(std.mem.endsWith(u8, b.log.text.items, "+ 05e3:0608 port 1 route 0 high\n+ 413c:2107 port 1 route 3 low Quiet Key\n"));
    }
    b.hc.restart_fails = true;
    b.hc.die();
    b.run(10);
    try testing.expect(std.mem.endsWith(u8, b.log.text.items, "failed\n"));
    try testing.expectEqual(null, b.host.poll());
}

test "tables full, DMA memory gone: refused, not crashed" {
    var b: Bench = undefined;
    try b.init(.{ .max_devices = 3, .max_hubs = 1, .max_hids = 1 });
    defer b.deinit();
    var h = bench.hub();
    var kbs: [4]sim.Hid = @splat(bench.keyboard());
    for (&kbs, 1..) |*k, n| h.plug(@intCast(n), k.device());
    b.hc.plug(1, h.device());
    b.run(6000);
    try testing.expectEqual(3, std.mem.count(u8, b.log.text.items, "+ "));
    b.platform.limit = 0;
    var kb = bench.keyboard();
    b.hc.plug(1, null);
    b.run(10);
    b.hc.plug(2, kb.device());
    b.run(500);
    b.platform.limit = 100;
}

test "a device too many does not keep the bus" {
    var b: Bench = undefined;
    try b.init(.{ .max_devices = 3 });
    defer b.deinit();
    var h = bench.hub();
    var kbs: [3]sim.Hid = @splat(bench.keyboard());
    for (&kbs, 1..) |*k, n| h.plug(@intCast(n), k.device());
    b.hc.plug(1, h.device());
    b.run(6000);
    b.log.text.clearRetainingCapacity();
    // One goes, so there is room for another, elsewhere.
    for (1..3) |n| h.plug(@intCast(n), null);
    b.run(100);
    var kb = bench.keyboard();
    b.hc.plug(2, kb.device());
    b.run(1000);
    try testing.expect(std.mem.endsWith(u8, b.log.text.items, "+ 413c:2107 port 2 route 0 low Quiet Key\n"));
    try testing.expect(b.host.busFree());
}

test "a request that fails as its device goes is not a refusal" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var kb = bench.keyboard();
    b.hc.plug(1, kb.device());
    for (0..500) |_| {
        if (b.host.devices[0].state == .enumerating) break;
        b.run(1);
    }
    try testing.expectEqual(.enumerating, b.host.devices[0].state);
    b.host.enumerator.step = .aborted; // its port has been found empty
    b.host.devices[0].state = .closing;
    for ([_]u8{ 0, 100 }) |attempts| { // with tries left, and without
        b.host.enumerator.attempts = attempts;
        b.host.enumerator.transfer.status = .bus_error;
        b.host.enumerator.onTransfer(&b.host);
        try testing.expectEqual(.bus_error, b.host.enumerator.transfer.status); // not sent again
    }
    try b.log.expect("");
    b.host.enumerator.step = .idle;
    b.host.devices[0] = .{};
}

test "a hub port switched off by an over-current is powered again once that is over" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var h = bench.hub();
    var kb = bench.keyboard();
    h.plug(3, kb.device());
    b.hc.plug(1, h.device());
    b.run(1500);
    b.log.text.clearRetainingCapacity();
    h.ports[3].powered = false;
    h.ports[3].over = true;
    h.ports[3].change |= 8;
    b.run(500);
    try testing.expect(!h.ports[3].powered);
    h.ports[3].over = false;
    h.ports[3].change |= 8;
    b.run(1000);
    try b.log.expect("-\n+ 413c:2107 port 1 route 3 low Quiet Key\n");
}

test "below a full-speed hub nothing is faster than full speed" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var h = bench.hub();
    h.speed = .full;
    var disk = bench.hub(); // says high speed
    h.plug(1, disk.device());
    b.hc.plug(1, h.device());
    b.run(1500);
    try testing.expectEqual(.full, b.hc.slots[1].params.speed);
}

test "unplugged at every moment of enumeration, nothing leaks and the bus is free again" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    for (0..60) |i| {
        var h = bench.hub();
        var kb = bench.keyboard();
        h.plug(3, kb.device());
        b.hc.plug(1, h.device());
        b.run(100 + i * 9);
        b.hc.plug(1, null);
        b.run(10);
        try testing.expect(b.host.busFree());
        try testing.expectEqual(1, b.platform.blocks.items.len);
        for (b.host.devices) |d| try testing.expectEqual(.free, d.state);
    }
}

/// Answers everything with random bytes, lengths and refusals.
const Chaos = struct {
    r: std.Random,
    speed: usb.hcd.Speed,
    base: *sim.Hid,

    fn device(self: *Chaos) sim.Device {
        return .{ .ctx = self, .speed = self.speed, .vtable = &.{ .control = control, .in = in, .out = out } };
    }
    fn mangle(self: *Chaos, reply: sim.Reply, data: []u8) sim.Reply {
        switch (self.r.uintLessThan(u8, 24)) {
            0 => return .stall,
            1 => return .err,
            2 => return .babble,
            3 => return .{ .ok = self.r.uintAtMost(usize, data.len) },
            4 => {
                self.r.bytes(data);
                return .{ .ok = data.len };
            },
            5, 6 => if (data.len > 0) {
                data[self.r.uintLessThan(usize, data.len)] = self.r.int(u8);
            },
            else => {},
        }
        return reply;
    }
    fn control(ctx: *anyopaque, s: usb.hcd.Setup, data: []u8) sim.Reply {
        const self: *Chaos = @ptrCast(@alignCast(ctx));
        return self.mangle(self.base.device().control(s, data), data);
    }
    fn in(ctx: *anyopaque, _: u8, data: []u8) sim.Reply {
        const self: *Chaos = @ptrCast(@alignCast(ctx));
        self.r.bytes(data);
        return self.mangle(.{ .ok = data.len }, data);
    }
    fn out(ctx: *anyopaque, _: u8, data: []const u8) sim.Reply {
        const self: *Chaos = @ptrCast(@alignCast(ctx));
        return if (self.r.uintLessThan(u8, 8) == 0) .stall else .{ .ok = data.len };
    }
};

test "hostile: devices answering at random never crash the host or leak" {
    var prng: std.Random.DefaultPrng = .init(0x6368_616f);
    const r = prng.random();
    var attached: usize = 0;
    for (0..150) |_| {
        var b: Bench = undefined;
        try b.init(.{});
        defer b.deinit();
        var kinds: [3]sim.Hid = .{ bench.keyboard(), bench.mouse(), bench.keyboard() };
        kinds[2].std_.device = &bench.hub_device;
        kinds[2].std_.configurations = &.{&bench.hub_config};
        if (r.boolean()) {
            kinds[2].std_.device = &bench.disk_device;
            kinds[2].std_.configurations = &.{&bench.disk_config};
        }
        var chaos: [3]Chaos = undefined;
        for (&chaos, &kinds, 1..) |*c, *k, n| {
            c.* = .{ .r = r, .speed = if (n == 3) .high else .low, .base = k };
            b.hc.plug(@intCast(n), c.device());
        }
        b.run(1500);
        attached += std.mem.count(u8, b.log.text.items, "+ ");
        for (1..4) |n| b.hc.plug(@intCast(n), null);
        b.run(10);
        try testing.expectEqual(1, b.platform.blocks.items.len);
        try testing.expect(b.host.busFree());
    }
    try testing.expect(attached > 200);
}

test "a hub that reports ports it does not have, or half a status" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var h = bench.hub();
    var kb = bench.keyboard();
    b.hc.plug(1, h.device());
    b.run(1500);
    h.noise = 0xffe1;
    b.run(100);
    for (b.hc.log.items) |s| if (s.request_type & 0x1f == 3) try testing.expect(s.index >= 1 and s.index <= 4);
    h.short_statuses = 2;
    h.plug(2, kb.device());
    b.run(1500);
    try testing.expectEqual(0, h.short_statuses);
    try testing.expect(std.mem.endsWith(u8, b.log.text.items, "route 2 low Quiet Key\n"));
}

test "a hub or keyboard whose reports only fail is reset, not asked for ever" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var h = bench.hub();
    var kb = bench.keyboard();
    b.hc.plug(1, h.device());
    b.hc.plug(2, kb.device());
    b.run(2000);
    b.log.text.clearRetainingCapacity();
    h.failing_reports = 1 << 40;
    h.ports[1].change = 0x10;
    b.run(1000);
    try testing.expect(std.mem.startsWith(u8, b.log.text.items, "-\n"));
    try testing.expect(h.std_.clears <= 15); // five times, on each of three tries
    h.failing_reports = 0;
    b.run(3000);
    b.log.text.clearRetainingCapacity();
    kb.fail_with = .err;
    kb.fail_count = 1 << 40;
    kb.push(&.{ 0, 0, 5, 0, 0, 0, 0, 0 });
    b.run(1000);
    try testing.expect(std.mem.startsWith(u8, b.log.text.items, "-\n"));
}

test "a reset that never ends does not keep the bus, and a port switched off is noticed" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var broken = bench.mouse();
    var kb = bench.keyboard();
    b.hc.ports[1].stuck = true;
    b.hc.plug(1, broken.device());
    b.run(200);
    b.hc.plug(2, kb.device());
    b.run(10_000);
    try b.log.expect("+ 413c:2107 port 2 route 0 low Quiet Key\n");
    b.hc.ports[2].enabled = false;
    b.hc.ports[2].changed.enable = true;
    try b.hc.events.append(testing.allocator, .{ .port = 2 });
    b.run(5); // at once, not when its transfers have failed often enough
    try b.log.expect("-\n");
    b.run(1000);
    try b.log.expect("+ 413c:2107 port 2 route 0 low Quiet Key\n");
}

test "ten milliseconds between a reset and the first request (USB 2.0 7.1.7.5)" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var kb = bench.keyboard();
    b.hc.plug(1, kb.device());
    for (0..500) |_| {
        if (b.hc.ports[1].resets > 0) break;
        b.run(1);
    }
    for (0..9) |_| {
        try testing.expectEqual(.free, b.host.devices[0].state);
        try b.hc.events.append(testing.allocator, .{ .port = 1 }); // looked at early all the same
        b.run(1);
    }
    b.run(1000);
    try testing.expectEqual(.active, b.host.devices[0].state);
}

test "a link below a SuperSpeed hub that failed is reset warm" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var top = bench.superHub();
    var below = bench.superHub();
    b.hc.plug(1, top.device());
    b.run(1000);
    top.plug(2, below.device());
    top.ports[2].enabled = false;
    top.ports[2].link = 6;
    b.run(1500);
    try testing.expectEqual(1, top.ports[2].warm_resets);
    try b.log.expect("+ 174c:3074 port 1 route 0 super\n+ 174c:3074 port 1 route 2 super\n");
}

test "a device whose reports are longer than there is room for is not listened to" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var kb = bench.keyboard();
    // 2000 bytes of generic desktop data.
    kb.std_.report = &.{ 5, 1, 9, 6, 0xa1, 1, 0x15, 0, 0x25, 1, 0x75, 8, 0x96, 0xd0, 7, 9, 0x30, 0x81, 2, 0xc0 };
    b.hc.plug(1, kb.device());
    b.run(1000);
    try testing.expectEqual(.active, b.host.devices[0].state);
    try testing.expectEqual(null, b.log.inputs[0]);
    for (b.hc.queue.items) |t| try testing.expect(t.endpoint != 0x81);
}

test "a hub that keeps reporting new devices does not keep another hub's waiting" {
    var worst: usize = 0;
    for (0..12) |phase| for ([_]bool{ false, true }) |first| {
        var b: Bench = undefined;
        try b.init(.{});
        defer b.deinit();
        var busy = bench.hub();
        busy.count = 15;
        var dud = bench.hub();
        dud.mute = true; // holds the bus until its time is up
        for (1..16) |n| busy.plug(@intCast(n), dud.device());
        var quiet = bench.hub();
        quiet.lag = 3; // and is slower to answer
        var kb = bench.keyboard();
        b.hc.plug(if (first) 2 else 1, busy.device());
        b.hc.plug(if (first) 1 else 2, quiet.device());
        b.run(1000 + phase * 97);
        try testing.expect(b.host.hubs[1].state != .free);
        const served = &b.host.hubs[@intFromBool(first)];
        quiet.plug(1, kb.device());
        const found = for (0..60_000) |i| {
            // A new device wherever the last one has been given up.
            for (busy.ports[1..16], served.ports[1..16]) |*there, *here| if (here.state == .failed) {
                there.change |= 1;
            };
            b.run(1);
            if (std.mem.find(u8, b.log.text.items, "Quiet Key") != null) break i;
        } else 60_000;
        worst = @max(worst, found);
    };
    try testing.expect(worst < 4_000); // the one under way when it was plugged in, and no more
}

test "a port is switched off before the bus is given to the next" {
    for ([_]bool{ false, true }) |sticky| {
        var b: Bench = undefined;
        try b.init(.{});
        defer b.deinit();
        var h = bench.hub();
        h.sticky = sticky;
        var dud = bench.hub();
        dud.mute = true;
        var kb = bench.keyboard();
        b.hc.plug(1, h.device());
        b.run(1000);
        h.lag = 20; // so that switching off takes longer than the next one's reset
        h.plug(1, dud.device());
        b.hc.plug(2, dud.device());
        b.run(200);
        h.plug(2, kb.device());
        for (0..60_000) |_| {
            b.run(1);
            const e = &b.host.enumerator;
            if (e.step == .idle or e.step == .aborted) continue;
            // Whoever is being enumerated is the only one switched on without an address.
            const at = b.host.devices[e.device].parent.?;
            if (!sticky and !(at.hub != null and at.port == 1)) try testing.expect(!h.ports[1].enabled);
            if (!(at.hub == null and at.port == 2)) try testing.expect(!b.hc.ports[2].enabled);
        }
        try testing.expectEqual(1, std.mem.count(u8, b.log.text.items, "Quiet Key"));
        try testing.expect(b.host.busFree());
    }
}

test "a hub that does not take its turn on the bus loses it" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var stubborn = bench.hub();
    var dud = bench.hub();
    dud.mute = true;
    b.hc.plug(1, stubborn.device());
    b.run(1000);
    // Port 3 has had the bus since, so the hub's port comes before it.
    var kb = bench.keyboard();
    b.hc.plug(3, kb.device());
    b.run(1000);
    b.hc.plug(3, null);
    b.run(10);
    b.log.text.clearRetainingCapacity();
    b.hc.plug(2, dud.device());
    b.run(200);
    stubborn.plug(1, dud.device());
    b.run(300); // it waits for the bus
    try testing.expectEqual(.waiting, b.host.hubs[0].ports[1].state);
    stubborn.mute = true;
    b.hc.plug(3, kb.device());
    const limit = for (0..5_000) |i| {
        b.run(1);
        if (std.mem.find(u8, b.log.text.items, "Quiet Key") != null) break i;
    } else 5_000;
    try testing.expect(limit < 3_500);
}

test "a device that answers only just in time does not hold the bus for long" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var slow = bench.hub();
    // Every configuration is one nobody can use, so all are asked for.
    var device = bench.hub_device;
    device[17] = 8;
    const useless = [_]u8{ 9, 2, 18, 0, 1, 1, 0, 0xe0, 50, 9, 4, 0, 0, 0, 0xff, 0, 0, 0 };
    slow.std_.device = &device;
    slow.std_.configurations = &@as([8][]const u8, @splat(&useless));
    slow.lag = 2900; // the third try is answered
    b.hc.plug(1, slow.device());
    b.run(150);
    try testing.expect(!b.host.busFree());
    b.run(12_000);
    try b.log.expect("refused port 1 route 0: no_response\n");
}

test "packet sizes: none is no pipe, and each speed has its own" {
    const allowed = usb.enumeration.packetSizeAllowed;
    const Speed = usb.hcd.Speed;
    for (std.enums.values(Speed)) |speed| for ([_]u8{ 2, 3 }) |attributes| for ([_]u8{ 1, 0x81 }) |address| {
        // With the bits for more transactions, too: they are no size.
        for ([_]u16{ 0, 0x800, 0x1800, 0xf800 }) |raw|
            try testing.expect(!allowed(.{ .address = address, .attributes = attributes, .max_packet_raw = raw, .interval = 1 }, speed));
        var count: usize = 0;
        for (0..0x800) |n| {
            if (allowed(.{ .address = address, .attributes = attributes, .max_packet_raw = @intCast(n), .interval = 1 }, speed)) count += 1;
        }
        const bulk = attributes == 2;
        try testing.expectEqual(@as(usize, switch (speed) {
            .low => if (bulk) 0 else 8,
            .full => if (bulk) 4 else 64,
            else => if (bulk) 1 else 1024,
        }), count);
    };
}

test "a disk whose pipe has no packet size, in either direction, is not bound" {
    const ok = [_]u8{ 9, 2, 32, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 2, 8, 6, 0x50, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 2, 2, 0, 2, 0 };
    var out: [usb.enumeration.max_binds]usb.enumeration.Bind = undefined;
    try testing.expectEqual(1, usb.enumeration.plan(try usb.descriptor.Configuration.parse(&ok), .high, false, &out).len);
    for ([_]usize{ 23, 30 }) |at| {
        var b = ok;
        b[at] = 0;
        try testing.expectEqual(0, usb.enumeration.plan(try usb.descriptor.Configuration.parse(&b), .high, false, &out).len);
    }
}
