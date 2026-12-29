//! The xHCI driver, with the whole stack above it, over the register model.

const std = @import("std");
const usb = @import("root.zig");
const sim = @import("testing/sim.zig");
const bench = @import("testing/bench.zig");
const Model = @import("testing/xhci_model.zig").Model;
const testing = std.testing;
const gpa = testing.allocator;

const Bench = @import("testing/xhci_bench.zig").Bench;
const plain = @import("testing/xhci_bench.zig").plain;

test "keyboard, mouse, hub and disk at once, in both context sizes" {
    for ([_]bool{ false, true }) |big| {
        var b: Bench = undefined;
        try b.init(if (big) struct {
            fn f(m: *Model) void {
                m.big_contexts = true;
                m.scratchpads = 40; // needs the high bits of the count
            }
        }.f else plain);
        defer b.deinit();
        try testing.expect(!b.model.bios_owned);
        const memory = try gpa.alloc(u8, 1 << 20);
        defer gpa.free(memory);
        @memset(memory, 0x5a);
        var h = bench.hub();
        var kb = bench.keyboard();
        var mouse = bench.mouse();
        var disk = bench.disk(memory);
        disk.std_.device = &bench.disk_ss_device;
        disk.std_.configurations = &.{&bench.disk_ss_config};
        disk.speed = .super;
        h.plug(2, kb.device());
        b.model.plug(1, h.device());
        b.model.plug(2, mouse.device());
        b.model.plug(5, disk.device());
        b.run(2500);
        const text = b.log.text.items;
        for ([_][]const u8{
            "+ 05e3:0608 port 1 route 0 high\n",  "+ 093a:2510 port 2 route 0 low\n",
            "+ 0951:1666 port 5 route 0 super\n", "+ 413c:2107 port 1 route 2 low Quiet Key\n",
            "disk 0: 2048 x 512 Pocket Disk\n",
        }) |line| try testing.expectEqual(1, std.mem.count(u8, text, line));
        b.log.text.clearRetainingCapacity();
        kb.push(&.{ 2, 0, 4, 0, 0, 0, 0, 0 });
        kb.push(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
        b.run(3);
        try b.log.expect("key 700e1 down\nkey 70004 down\nkey 70004 up\nkey 700e1 up\n");
        mouse.push(&.{ 1, 5, 0xfb });
        b.run(3);
        try b.log.expect("move 5,-5 buttons 1 wheel 0\n");
        try testing.expect(b.model.interrupts > 0);
        for (1..6) |n| b.model.plug(@intCast(n), null);
        b.run(50);
        try testing.expectEqual(b.idleBlocks(), b.platform.blocks.items.len);
    }
}

test "a stalled, broken or babbling input endpoint is recovered and keeps working" {
    for ([_]sim.Reply{ .stall, .err, .babble }) |reply| {
        var b: Bench = undefined;
        try b.init(plain);
        defer b.deinit();
        var kb = bench.keyboard();
        b.model.plug(1, kb.device());
        b.run(400);
        b.log.text.clearRetainingCapacity();
        kb.fail_with = reply;
        kb.fail_count = 3;
        b.run(500);
        kb.push(&.{ 0, 0, 5, 0, 0, 0, 0, 0 });
        b.run(5);
        try b.log.expect("key 70005 down\n");
        // Once more for endpoint 0, when the keyboard stalled SET_IDLE.
        try testing.expectEqual(4, b.model.commands_seen[14]);
        try testing.expectEqual(3, kb.std_.clears);
    }
}

test "an input endpoint that stands without a word is started again" {
    for ([_]enum { ring, halt, wrong }{ .ring, .halt, .wrong }) |how| {
        var b: Bench = undefined;
        try b.init(plain);
        defer b.deinit();
        var kb = bench.keyboard();
        if (how == .ring) b.model.lose_rings = 1;
        b.model.plug(1, kb.device());
        b.run(400);
        const slot = b.xhci.devices[0].slot;
        switch (how) {
            .ring => {},
            .halt => b.model.setState(slot, 3, 2),
            .wrong => b.model.setState(slot, 3, 4),
        }
        if (how != .ring) try testing.expectEqualStrings(if (how == .halt) "halted" else "error", b.xhci.endpointSays(0, 0x81));
        b.log.text.clearRetainingCapacity();
        b.run(3500);
        kb.push(&.{ 0, 0, 5, 0, 0, 0, 0, 0 });
        b.run(5);
        try b.log.expect("key 70005 down\n");
        try testing.expectEqualStrings("running", b.xhci.endpointSays(0, 0x81));
    }
}

test "an input endpoint that never recovers resets the device, then gives it up" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    var kb = bench.keyboard();
    b.model.plug(1, kb.device());
    b.run(400);
    kb.fail_with = .err;
    kb.fail_count = 1 << 40;
    b.run(20_000);
    try testing.expectEqual(3, std.mem.count(u8, b.log.text.items, "+ 413c"));
    try testing.expectEqual(3, std.mem.count(u8, b.log.text.items, "-\n"));
    try testing.expectEqual(b.idleBlocks(), b.platform.blocks.items.len);
}

test "a device that stops answering times out through Stop Endpoint" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    var quiet = Quiet{};
    b.model.plug(1, quiet.device());
    b.run(15_000);
    try b.log.expect("refused port 1 route 0: no_response\nrefused port 1 route 0: no_response\nrefused port 1 route 0: no_response\n");
    try testing.expectEqual(9, b.model.commands_seen[15]);
    try testing.expectEqual(9, b.model.commands_seen[16]);
    try testing.expectEqual(b.idleBlocks(), b.platform.blocks.items.len);
}

test "polling only when told to is enough, for silent devices too" {
    var b: Bench = undefined;
    try b.init(struct {
        fn f(m: *Model) void {
            m.guarded = true;
        }
    }.f);
    defer b.deinit();
    const memory = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(memory);
    var quiet = Quiet{};
    var h = bench.hub();
    var kb = bench.keyboard();
    var disk = bench.disk(memory);
    h.plug(2, kb.device());
    b.model.plug(1, quiet.device());
    b.model.plug(2, h.device());
    b.model.plug(3, disk.device());
    _ = b.runLazily(20_000);
    const text = b.log.text.items;
    try testing.expectEqual(3, std.mem.count(u8, text, "refused port 1 route 0: no_response\n"));
    try testing.expectEqual(1, std.mem.count(u8, text, "+ 413c:2107 port 2 route 2 low Quiet Key\n"));
    try testing.expectEqual(1, std.mem.count(u8, text, "disk 0: 128 x 512 Pocket Disk\n"));
    // Everything has settled: with nothing to time, it is left alone.
    try testing.expectEqual(null, b.host.poll());
    try testing.expectEqual(1, b.runLazily(10_000));
    // A hub that falls silent in mid-conversation is noticed by the clock alone.
    b.log.text.clearRetainingCapacity();
    h.mute = true;
    h.ports[1].change = 0x10;
    _ = b.runLazily(60_000);
    try testing.expect(std.mem.startsWith(u8, b.log.text.items, "-\n-\n"));
}

const Quiet = struct {
    fn device(self: *Quiet) sim.Device {
        return .{ .ctx = self, .speed = .high, .vtable = &.{ .control = control, .in = in, .out = out } };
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

test "a SuperSpeed link that fails or never comes up is reset warm, and its disk is found" {
    for ([_]Model.Link{ .inactive, .compliance }) |link| {
        for ([_]bool{ false, true }) |working| {
            var b: Bench = undefined;
            try b.init(plain);
            defer b.deinit();
            const memory = try gpa.alloc(u8, 1 << 20);
            defer gpa.free(memory);
            var disk = bench.disk(memory);
            disk.std_.device = &bench.disk_ss_device;
            disk.std_.configurations = &.{&bench.disk_ss_config};
            disk.speed = .super;
            if (working) {
                b.model.plug(5, disk.device());
                b.run(1000);
            }
            const before = std.mem.count(u8, b.log.text.items, "disk 0: 2048 x 512");
            try testing.expectEqual(@intFromBool(working), before);
            b.model.breakLink(5, disk.device(), link);
            _ = b.runLazily(3000);
            try testing.expectEqual(before + 1, std.mem.count(u8, b.log.text.items, "disk 0: 2048 x 512"));
        }
    }
}

test "an idle controller wakes for lost links only if it can lose them without a word" {
    for ([_]bool{ false, true }) |guarded| {
        var b: Bench = undefined;
        try b.init(if (guarded) struct {
            fn f(m: *Model) void {
                m.guarded = true;
            }
        }.f else plain);
        defer b.deinit();
        b.run(100);
        const calls = b.runLazily(10_000);
        try testing.expect(if (guarded) calls < 3 else calls >= 9 and calls < 15);
    }
}

test "a hung command is aborted and the rest go on" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    var kb = bench.keyboard();
    b.model.hang_commands = 1;
    b.model.plug(1, kb.device());
    b.run(7000);
    try b.log.expect("refused port 1 route 0: no_response\n+ 413c:2107 port 1 route 0 low Quiet Key\n");
    try testing.expectEqual(1, b.model.resets);
}

test "an abort that hangs too brings a controller reset" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    var kb = bench.keyboard();
    b.model.hang_commands = 1;
    b.model.hang_abort = true;
    b.model.plug(1, kb.device());
    b.run(12_000);
    try b.log.expect("restarted\n+ 413c:2107 port 1 route 0 low Quiet Key\n");
}

test "internal errors: everything handed back, controller reset, devices found again" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    const memory = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(memory);
    var disk = bench.disk(memory);
    b.model.plug(1, disk.device());
    b.run(500);
    b.log.text.clearRetainingCapacity();
    const mem = try b.dma(65536);
    defer b.platform.platform().dmaFree(mem);
    var q: [3]usb.DiskRequest = @splat(.{ .op = .read, .blocks = 8, .buffer = mem.phys });
    for (&q) |*x| try b.host.submitDisk(0, x);
    _ = b.host.poll();
    b.model.internal_error = true;
    b.run(500);
    for (q) |x| try testing.expectEqual(.gone, x.result);
    try b.log.expect("disk 0 gone\n-\nrestarted\n+ 0951:1666 port 1 route 0 high DataTraveler\ndisk 0: 128 x 512 Pocket Disk\n");
    b.model.system_error = true;
    b.run(500);
    try b.log.expect("disk 0 gone\n-\nrestarted\n+ 0951:1666 port 1 route 0 high DataTraveler\ndisk 0: 128 x 512 Pocket Disk\n");
    // The card is pulled out of the machine: registers read as all ones.
    b.model.gone = true;
    b.run(50);
    try b.log.expect("disk 0 gone\n-\nfailed\n");
}

test "poll never waits, whatever the controller does" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    const memory = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(memory);
    var disk = bench.disk(memory);
    b.model.plug(1, disk.device());
    b.run(500);
    b.log.text.clearRetainingCapacity();
    const mem = try b.dma(4096);
    defer b.platform.platform().dmaFree(mem);
    b.platform.waited = 0;
    b.model.internal_error = true;
    b.run(500);
    try b.log.expect("disk 0 gone\n-\nrestarted\n+ 0951:1666 port 1 route 0 high DataTraveler\ndisk 0: 128 x 512 Pocket Disk\n");
    try testing.expectEqual(0, b.platform.waited);

    // A reset that does not end: nothing is handed back while the controller may still write.
    var q: usb.DiskRequest = .{ .op = .read, .blocks = 8, .buffer = mem.phys };
    try b.host.submitDisk(0, &q);
    _ = b.host.poll();
    b.model.never_ready = true;
    b.model.internal_error = true;
    b.run(900);
    try testing.expectEqual(.pending, q.result);
    try testing.expectEqual(0, b.platform.cut_off);
    b.run(300);
    try testing.expectEqual(.gone, q.result);
    try testing.expectEqual(1, b.platform.cut_off);
    try b.log.expect("disk 0 gone\n-\nfailed\n");
    try testing.expectEqual(0, b.platform.waited);
}

test "a refused command fails its device, not the controller" {
    for ([_][2]u8{ .{ 9, 9 }, .{ 11, 4 }, .{ 12, 8 }, .{ 12, 17 } }) |x| {
        var b: Bench = undefined;
        try b.init(plain);
        defer b.deinit();
        var kb = bench.keyboard();
        b.model.refuse_kind = @intCast(x[0]);
        b.model.refuse_code = x[1];
        b.model.plug(1, kb.device());
        b.run(900);
        try testing.expect(std.mem.startsWith(u8, b.log.text.items, "refused"));
        try testing.expect(std.mem.endsWith(u8, b.log.text.items, "+ 413c:2107 port 1 route 0 low Quiet Key\n"));
        try testing.expectEqual(1, b.model.resets);
    }
}

test "pulled out at every moment, over and over" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    const memory = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(memory);
    for (0..160) |i| {
        var disk = bench.disk(memory);
        disk.reset();
        b.model.plug(1, disk.device());
        b.run(100 + i);
        b.model.plug(1, null);
        b.run(8);
        try testing.expectEqual(b.idleBlocks(), b.platform.blocks.items.len);
    }
}

test "controllers that make no sense are refused" {
    var b: Bench = undefined;
    try testing.expectError(error.BadRegisters, b.init(struct {
        fn f(m: *Model) void {
            m.gone = true;
        }
    }.f));
    try testing.expectError(error.Timeout, b.init(struct {
        fn f(m: *Model) void {
            m.never_ready = true;
        }
    }.f));
}

test "a controller is not given memory that it cannot reach" {
    const narrow = struct {
        fn f(m: *Model) void {
            m.narrow = true;
            m.platform.next_phys = 0x1000_0000;
        }
    }.f;
    var b: Bench = undefined;
    try b.init(narrow);
    defer b.deinit();
    try testing.expectEqual(1 << 32, b.xhci.reach);
    const memory = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(memory);
    var disk = bench.disk(memory);
    b.model.plug(1, disk.device());
    b.run(500);
    const hc = b.xhci.controller();
    for ([_]struct { u64, u32 }{ .{ 1 << 32, 1 }, .{ (1 << 32) - 512, 513 }, .{ 0x1_2340_0000, 512 }, .{ std.math.maxInt(u64), 1 } }) |x| {
        var t: usb.hcd.Transfer = .{ .device = 0, .endpoint = 0x81, .buffer = x[0], .length = x[1] };
        try testing.expectError(error.Invalid, hc.submit(&t));
    }
    b.model.halted = true;
    var last: usb.hcd.Transfer = .{ .device = 0, .endpoint = 0x81, .buffer = (1 << 32) - 512, .length = 512 };
    try hc.submit(&last);
    b.model.halted = false;
}

test "a controller that says it reaches everything, and is known not to" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    try testing.expectEqual(std.math.maxInt(u64), b.xhci.reach);
    // The platform's memory lies above 4 GiB, and below 64.
    var model: Model = .{ .platform = &b.platform };
    try testing.expectError(error.OutOfDma, usb.xhci.Controller.init(gpa, b.platform.platform(), model.mmio(), .{ .reach = 1 << 32 }));
    var second: usb.xhci.Controller = try .init(gpa, b.platform.platform(), model.mmio(), .{ .reach = 1 << 36 });
    defer second.deinit();
    try testing.expectEqual(1 << 36, second.reach);
}

test "transfers are cut at 64 KiB boundaries with the packets left counted" {
    // §4.11.2.4's rule worked by hand: 70000 bytes from 0x1FF00, packets of 512.
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    const memory = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(memory);
    var disk = bench.disk(memory);
    b.model.plug(1, disk.device());
    b.run(500);
    const hc = b.xhci.controller();
    var t: usb.hcd.Transfer = .{ .device = 0, .endpoint = 0x81, .buffer = 0x1ff00, .length = 70000 };
    const ring = &b.xhci.devices[0].endpoints[3].ring;
    const first = ring.enqueue;
    b.model.halted = true; // look, do not run
    try hc.submit(&t);
    const expected = [_][2]u64{ .{ 0x1ff00, 256 | 31 << 17 }, .{ 0x20000, 65536 | 9 << 17 }, .{ 0x30000, 4208 } };
    for (expected, 0..) |e, i| {
        const trb = ring.at(first + @as(u16, @intCast(i)));
        try testing.expectEqual(e[0], trb.parameter);
        try testing.expectEqual(e[1], trb.status);
        try testing.expectEqual(i < 2, trb.control & 1 << 4 != 0);
        try testing.expectEqual(i == 2, trb.control & 1 << 5 != 0);
    }
    try testing.expectError(error.Invalid, hc.submit(@constCast(&usb.hcd.Transfer{ .device = 0, .endpoint = 0x83, .length = 1 })));
    try testing.expectError(error.Invalid, hc.submit(@constCast(&usb.hcd.Transfer{ .device = 9, .endpoint = 0x81, .length = 1 })));
    try testing.expectError(error.Invalid, hc.submit(@constCast(&usb.hcd.Transfer{ .device = 0, .endpoint = 0x81, .length = usb.xhci.max_transfer + 1 })));
    var many: [120]usb.hcd.Transfer = @splat(.{ .device = 0, .endpoint = 0x81, .buffer = 0x1ff00, .length = 70000 });
    var accepted: usize = 0;
    for (&many) |*m| if (hc.submit(m)) |_| {
        accepted += 1;
    } else |e| try testing.expectEqual(error.Busy, e);
    try testing.expectEqual((255 - 1 - 3) / 3, accepted);
    b.model.halted = false;
}

test "the second event of a short transfer does not touch the transfer behind it" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    const memory = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(memory);
    var disk = bench.disk(memory);
    b.model.plug(1, disk.device());
    b.run(500);
    const mem = try b.dma(70_000);
    defer b.platform.platform().dmaFree(mem);
    // Two TRBs, 100 bytes arrive: §4.10.1.1 has the controller report the first TRB as short
    // and then the last one too, by when the next transfer is at the head of the queue.
    disk.state = .data_in;
    disk.reply = memory[0..100];
    disk.length = 70_000;
    var first: usb.hcd.Transfer = .{ .device = 0, .endpoint = 0x81, .buffer = mem.phys, .length = 70_000 };
    var second: usb.hcd.Transfer = .{ .device = 0, .endpoint = 0x81, .buffer = mem.phys, .length = 13 };
    try b.host.submit(&first);
    try b.host.submit(&second);
    b.run(5);
    try testing.expectEqual(.ok, first.status);
    try testing.expectEqual(100, first.actual);
    try testing.expectEqual(.ok, second.status);
    try testing.expectEqual(13, second.actual);
    try testing.expectEqualStrings("USBS", mem.bytes[0..4]);
}

test "intervals (xHCI table 6-12)" {
    const c = struct {
        fn f(n: u8) usb.hcd.EndpointConfig {
            return .{ .address = 0x81, .kind = .interrupt, .max_packet = 8, .interval = n };
        }
    }.f;
    // Full and low speed: 1..255 ms become 2^3..2^10 units of 125 µs, never slower than asked.
    for ([_][2]u8{ .{ 0, 3 }, .{ 1, 3 }, .{ 2, 4 }, .{ 7, 5 }, .{ 8, 6 }, .{ 10, 6 }, .{ 16, 7 }, .{ 255, 10 } }) |x| {
        try testing.expectEqual(x[1], usb.xhci.interval(c(x[0]), .full));
        try testing.expectEqual(x[1], usb.xhci.interval(c(x[0]), .low));
    }
    for ([_][2]u8{ .{ 0, 0 }, .{ 1, 0 }, .{ 4, 3 }, .{ 16, 15 }, .{ 200, 15 } }) |x| {
        try testing.expectEqual(x[1], usb.xhci.interval(c(x[0]), .high));
    }
}

test "a device cannot have more bandwidth set aside than its endpoint can use" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    var h = bench.superHub();
    var config = bench.hub_ss_config;
    config[27] = 15; // bMaxBurst, for an interrupt endpoint at most 2
    config[29..31].* = .{ 0xff, 0xff }; // wBytesPerInterval
    h.std_.configurations = &.{&config};
    b.model.plug(5, h.device());
    b.run(1500);
    const context = for (b.model.slots) |s| {
        if (s.addressed) break s.context;
    } else return error.NoHub;
    const e = b.platform.at(context + 3 * 32, 32); // endpoint 1 in
    try testing.expectEqual(2, e[5]);
    try testing.expectEqual(3 * 2, @as(u32, e[3]) << 16 | std.mem.readInt(u16, e[18..20], .little));
}
