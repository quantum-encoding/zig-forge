//! The stack on the second controller model (`testing/adversary.zig`): the cases an audit found
//! worth pinning down one by one, and a few lives among hostile devices. `zig build adversary`
//! runs those for as long as asked.

const std = @import("std");
const usb = @import("root.zig");
const adversary = @import("testing/adversary.zig");
const Rig = adversary.Rig;
const testing = std.testing;
const gpa = testing.allocator;

const Bed = struct {
    prng: std.Random.DefaultPrng,
    g: Rig,

    fn init(seed: u64) !*Bed {
        const b = try gpa.create(Bed);
        b.prng = .init(seed);
        try b.g.init(gpa, b.prng.random(), seed & 1 != 0, 3);
        return b;
    }
    fn deinit(b: *Bed) void {
        b.g.deinit();
        gpa.destroy(b);
    }
    fn dev(b: *Bed, kind: anytype, speed: usb.hcd.Speed) !*adversary.Device {
        return adversary.make(gpa, b.prng.random(), &b.g.mem.now, kind, speed, null);
    }
    fn count(b: *Bed) usize {
        return std.mem.count(bool, &b.g.attached, &.{true});
    }
    fn finish(b: *Bed, q: *const usb.DiskRequest) !usb.storage.Result {
        const S = struct {
            fn f(x: *const usb.DiskRequest) bool {
                return x.result != .pending;
            }
        };
        if (!b.g.until(200_000, q, S.f)) return error.TestTimeout;
        return q.result;
    }
};

test "after a command is aborted the next one is fetched from the ring, above 4 GiB too" {
    const b = try Bed.init(1);
    defer b.deinit();
    const mute = try b.dev(.keyboard, .full);
    defer adversary.destroy(gpa, mute);
    const kb = try b.dev(.keyboard, .low);
    defer adversary.destroy(gpa, kb);
    b.g.xhc.hang_kind = 11;
    b.g.xhc.hang_count = 1;
    b.g.xhc.plug(1, mute);
    b.g.run(200);
    b.g.xhc.plug(2, kb);
    b.g.run(8000);
    try testing.expectEqual(2, b.count());
    try testing.expectEqual(0, b.g.restarts);
}

test "DMA memory runs out at every allocation in turn: nothing is freed that was not given" {
    const b = try Bed.init(2);
    defer b.deinit();
    const disk = try b.dev(.disk, .high);
    defer adversary.destroy(gpa, disk);
    for (0..8) |n| {
        b.g.mem.fail_after = n;
        b.g.xhc.plug(1, disk);
        b.g.run(1500);
        b.g.mem.fail_after = null;
        try testing.expectEqual(1, b.count());
        b.g.xhc.plug(1, null);
        b.g.run(50);
        try testing.expectEqual(b.g.idleBlocks(), b.g.mem.live);
    }
}

test "a buffer comes back only when the controller is done with it" {
    const b = try Bed.init(3);
    defer b.deinit();
    const disk = try b.dev(.disk, .high);
    defer adversary.destroy(gpa, disk);
    b.g.xhc.plug(1, disk);
    b.g.run(1000);
    const mem = try b.g.mem.platform().dmaAlloc(4096, 4096);
    defer b.g.mem.platform().dmaFree(mem);
    disk.lose_data = 1;
    b.g.xhc.hang_kind = 15; // Stop Endpoint does not end by itself
    b.g.xhc.hang_count = 1;
    var q: usb.DiskRequest = .{ .op = .read, .lba = 5, .blocks = 8, .buffer = mem.phys };
    try b.g.host.submitDisk(0, &q);
    // Until the driver has given up on the command.
    const S = struct {
        fn f(x: *Rig) bool {
            return x.xhc.hang_count == 0 and !x.xhc.command_running;
        }
    };
    _ = b.g.until(60_000, &b.g, S.f);
    _ = b.g.host.poll();
    // The disk finds its tongue: whatever it says now must not land in memory that is ours.
    const mine = b.g.xhci.done_head == null and b.g.xhci.devices[0].endpoints[3].head == null;
    if (mine) {
        @memset(mem.bytes, 0xee);
        disk.lose_data = 0;
        b.g.xhc.tick();
        try testing.expect(std.mem.allEqual(u8, mem.bytes, 0xee));
    }
    disk.lose_data = 0;
    _ = try b.finish(&q);
}

test "reset recovery puts both sides' data toggles back in step" {
    // A few reads and writes first, so that the toggles stand differently each time.
    for (0..6) |before| for ([_]bool{ false, true }) |lost| {
        const b = try Bed.init(4 + before);
        defer b.deinit();
        const disk = try b.dev(.disk, .high);
        defer adversary.destroy(gpa, disk);
        b.g.xhc.plug(1, disk);
        b.g.run(1000);
        const mem = try b.g.mem.platform().dmaAlloc(4096, 4096);
        defer b.g.mem.platform().dmaFree(mem);
        for (0..before) |i| {
            var q: usb.DiskRequest = .{ .op = if (i % 2 == 0) .write else .read, .lba = 9, .blocks = @intCast(1 + i % 3), .buffer = mem.phys };
            try b.g.host.submitDisk(0, &q);
            try testing.expectEqual(.ok, try b.finish(&q));
        }
        const resets = disk.bus_resets;
        if (lost) disk.lose_data = 1 else disk.bad_status = 1;
        var q: usb.DiskRequest = .{ .op = .read, .lba = 5, .blocks = 8, .buffer = mem.phys };
        try b.g.host.submitDisk(0, &q);
        const S = struct {
            fn f(x: *adversary.Device) bool {
                return x.bot_resets > 0;
            }
        };
        try testing.expect(b.g.until(40_000, disk, S.f));
        disk.lose_data = 0;
        try testing.expectEqual(.ok, try b.finish(&q));
        try testing.expectEqualSlices(u8, disk.store[5 * 512 ..][0..4096], mem.bytes);
        try testing.expectEqual(1, disk.bot_resets);
        try testing.expectEqual(resets, disk.bus_resets);
        try testing.expectEqual(0, b.g.xhc.toggle_losses);
    };
}

test "a network card goes on after a fault, with both sides' data toggles in step" {
    const devices = @import("testing/adversary_devices.zig");
    const Fault = @FieldType(adversary.Device, "net_fault");
    const S = struct {
        fn both(g: *Rig, card: *adversary.Device, n: usize) !void {
            var buf: [1518]u8 = undefined;
            for (0..n) |i| try g.host.sendFrame(0, devices.netFrame(@intCast(40 + i), &buf));
            card.net_send += n;
        }
    };
    for ([_]usb.hcd.Speed{ .full, .high, .super }) |speed| for (0..5) |before| for ([_]Fault{ .{ .stall, .none }, .{ .err, .none }, .{ .none, .stall }, .{ .none, .err } }) |fault| {
        errdefer std.debug.print("{t} speed, {d} frames before, {any}\n", .{ speed, before, fault });
        const b = try Bed.init(20 + before);
        defer b.deinit();
        const card = try b.dev(.network, speed);
        defer adversary.destroy(gpa, card);
        b.g.xhc.plug(if (speed.isSuper()) adversary.first_super else 1, card);
        b.g.run(1000);
        try testing.expect(b.g.cards[0]);
        const resets = card.bus_resets;
        try S.both(&b.g, card, before);
        b.g.run(200);
        try testing.expectEqual(before, card.net_good);
        try testing.expectEqual(before, b.g.frames_good);
        try testing.expectEqual(0, b.g.xhc.toggle_losses);

        // Frames are lost here, and nothing else.
        card.net_fault = fault;
        try S.both(&b.g, card, 4);
        b.g.run(400);
        const sent = card.net_good;
        const came = b.g.frames_good;
        const losses = b.g.xhc.toggle_losses;
        // A halt takes everything with it that waited to be sent.
        try testing.expect(sent >= before + @as(usize, if (fault[0] == .stall) 0 else 2) and came >= before + 2);
        try testing.expect(losses <= 1);

        for (0..3) |_| {
            try S.both(&b.g, card, 5);
            b.g.run(200);
        }
        try testing.expectEqual(sent + 15, card.net_good);
        try testing.expectEqual(came + 15, b.g.frames_good);
        try testing.expectEqual(losses, b.g.xhc.toggle_losses);
        try testing.expectEqual(resets, card.bus_resets);
    };
}

test "a transfer caught half done by its neighbour's timeout goes on where it was" {
    var caught: usize = 0;
    for (0..60) |seed| {
        const b = try Bed.init(100 + seed);
        defer b.deinit();
        const disk = try b.dev(.disk, .high);
        defer adversary.destroy(gpa, disk);
        b.g.xhc.plug(1, disk);
        b.g.run(1000);
        const mem = try b.g.mem.platform().dmaAlloc(60_000, 4096);
        defer b.g.mem.platform().dmaFree(mem);
        const dev = for (b.g.attached, 0..) |a, i| {
            if (a) break i;
        } else unreachable;
        for (disk.buf[0..60_000], 0..) |*x, i| x.* = @truncate(i / 512);
        disk.phase = .data_in;
        disk.buf_at = 0;
        disk.buf_len = 58_000;
        disk.length = 58_000;
        disk.stall_at = std.math.maxInt(usize);
        disk.lose_data = 1;
        var first: usb.hcd.Transfer = .{ .device = @intCast(dev), .endpoint = 0x81, .buffer = mem.phys, .length = 512, .timeout_ms = 2 };
        var second: usb.hcd.Transfer = .{ .device = @intCast(dev), .endpoint = 0x81, .buffer = mem.phys + 512, .length = 57_488 };
        try b.g.host.submit(&first);
        try b.g.host.submit(&second);
        b.g.step(2_100_000);
        _ = b.g.host.poll(); // sends Stop Endpoint
        disk.lose_data = 0;
        const S = struct {
            fn f(x: *usb.hcd.Transfer) bool {
                return x.status != .pending and !x.busy;
            }
        };
        try testing.expect(b.g.until(2000, &second, S.f));
        if (first.status != .ok) continue;
        caught += 1;
        try testing.expectEqual(57_488, second.actual);
        for (mem.bytes[0..58_000], 0..) |x, i| try testing.expectEqual(@as(u8, @truncate(i / 512)), x);
    }
    try testing.expect(caught > 10);
}

fn attachDisk(b: *Bed, port: usize, product: u8) !*adversary.Device {
    const d = try b.dev(.disk, .high);
    d.device[10] = product;
    b.g.xhc.plug(port, d);
    b.g.run(1000);
    return d;
}

test "a command behind a hung one is not given up with it" {
    const b = try Bed.init(5);
    defer b.deinit();
    const one = try attachDisk(b, 1, 1);
    defer adversary.destroy(gpa, one);
    const two = try attachDisk(b, 2, 2);
    defer adversary.destroy(gpa, two);
    b.g.xhc.hang_kind = 12;
    b.g.xhc.hang_count = 1;
    const before = b.g.xhc.commands[13];
    try b.g.host.hc.restartEndpoints(b.g.find(1).?, &.{ 0x81, 0x01 });
    try b.g.host.hc.setMaxPacket0(b.g.find(2).?, 64);
    b.g.run(20_000);
    try testing.expectEqual(before + 1, b.g.xhc.commands[13]);
    try testing.expectEqual(0, b.g.restarts);
}

test "a slot that would not be given up: the controller is reset before its memory is reused" {
    const b = try Bed.init(6);
    defer b.deinit();
    const kb = try b.dev(.keyboard, .low);
    defer adversary.destroy(gpa, kb);
    b.g.xhc.plug(1, kb);
    b.g.run(1000);
    b.g.xhc.hang_kind = 10;
    b.g.xhc.hang_count = 1;
    b.g.xhc.plug(1, null);
    b.g.run(20_000);
    try testing.expectEqual(1, b.g.restarts);
    try testing.expectEqual(b.g.idleBlocks(), b.g.mem.live);
}

test "an endpoint found halted when it is to be stopped is reset" {
    const b = try Bed.init(7);
    defer b.deinit();
    const disk = try attachDisk(b, 1, 1);
    defer adversary.destroy(gpa, disk);
    const mem = try b.g.mem.platform().dmaAlloc(4096, 4096);
    defer b.g.mem.platform().dmaFree(mem);
    const resets = b.g.xhc.commands[14];
    b.g.xhc.blind = true;
    disk.halted[1] |= 2;
    var q: usb.DiskRequest = .{ .op = .read, .lba = 5, .blocks = 8, .buffer = mem.phys };
    try b.g.host.submitDisk(0, &q);
    try testing.expectEqual(.ok, try b.finish(&q));
    try testing.expectEqualSlices(u8, disk.store[5 * 512 ..][0..4096], mem.bytes);
    try testing.expectEqual(resets + 1, b.g.xhc.commands[14]);
}

test "toggles are not started over under a transfer" {
    const b = try Bed.init(8);
    defer b.deinit();
    const disk = try attachDisk(b, 1, 1);
    defer adversary.destroy(gpa, disk);
    const mem = try b.g.mem.platform().dmaAlloc(4096, 4096);
    defer b.g.mem.platform().dmaFree(mem);
    const dev = b.g.find(1).?;
    var t: usb.hcd.Transfer = .{ .device = dev, .endpoint = 0x81, .buffer = mem.phys, .length = 512, .timeout_ms = 50 };
    try b.g.host.submit(&t);
    try testing.expectError(error.Busy, b.g.host.hc.restartEndpoints(dev, &.{ 0x81, 0x01 }));
    try testing.expectError(error.Invalid, b.g.host.hc.restartEndpoints(dev, &.{0x83}));
    b.g.run(200);
    try testing.expectEqual(.timed_out, t.status);
    try b.g.host.hc.restartEndpoints(dev, &.{ 0x81, 0x01 });
    b.g.run(20);
}

test "a root port switched off by an over-current is powered again once that is over" {
    const b = try Bed.init(9);
    defer b.deinit();
    const p = &b.g.xhc.ports[2];
    const event: usb.xhci.Trb = .{ .parameter = 2 << 24, .status = 1 << 24, .control = 34 << 10 };
    b.g.run(10);
    p.sc = p.sc & ~@as(u32, 1 << 9) | 1 << 3 | 1 << 20;
    b.g.xhc.event(event);
    b.g.run(200);
    try testing.expectEqual(0, p.sc & (1 << 9 | 1 << 20));
    p.sc = p.sc & ~@as(u32, 1 << 3) | 1 << 20;
    b.g.xhc.event(event);
    b.g.run(200);
    try testing.expectEqual(1 << 9, p.sc & (1 << 9 | 1 << 20));
}

test "a controller that hands out a slot twice, or loses events" {
    const b = try Bed.init(10);
    defer b.deinit();
    const kb = try b.dev(.keyboard, .low);
    defer adversary.destroy(gpa, kb);
    const other = try b.dev(.keyboard, .low);
    defer adversary.destroy(gpa, other);
    b.g.xhc.plug(1, kb);
    b.g.run(1000);
    b.g.xhc.one_slot = true;
    b.g.xhc.plug(2, other);
    b.g.run(5000);
    try testing.expectEqual(1, b.count());
    try testing.expectEqual(3, b.g.refused);
    try testing.expectEqual(1, kb.slot);
    b.g.xhc.one_slot = false;
    b.g.xhc.event(.{ .status = 21 << 24, .control = 37 << 10 });
    b.g.run(5000);
    try testing.expectEqual(1, b.g.restarts);
    try testing.expectEqual(2, b.count());
}

test "lives among hostile devices" {
    var t: adversary.Totals = .{};
    for (0..6) |seed| try adversary.life(gpa, seed, &t);
    try testing.expect(t.keyboards > 0 and t.jobs_ok > 0 and t.refused > 0);
}
