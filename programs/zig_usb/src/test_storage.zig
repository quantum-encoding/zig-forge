//! Bulk-Only Transport and SCSI: frames against the specifications' layouts, disks that work,
//! disks that do not.

const std = @import("std");
const usb = @import("root.zig");
const scsi = usb.scsi;
const sim = @import("testing/sim.zig");
const bench = @import("testing/bench.zig");
const testing = std.testing;
const gpa = testing.allocator;

const Rig = struct {
    b: bench.Bench,
    memory: []u8,
    disk: sim.Disk,
    mem: usb.Dma,

    fn init(self: *Rig, setup: *const fn (*sim.Disk) void) !void {
        try self.b.init(.{});
        self.memory = try gpa.alloc(u8, 256 * 512);
        for (self.memory, 0..) |*x, i| x.* = @truncate(i *% 31 ^ i >> 9);
        self.disk = bench.disk(self.memory);
        setup(&self.disk);
        self.mem = try self.b.dma(256 * 512);
        self.b.hc.plug(1, self.disk.device());
        self.b.run(300);
    }

    fn deinit(self: *Rig) void {
        self.b.hc.plug(1, null);
        self.b.run(10);
        self.b.platform.platform().dmaFree(self.mem);
        self.b.deinit();
        gpa.free(self.memory);
    }

    fn io(self: *Rig, op: usb.storage.Operation, lba: u64, blocks: u32) !usb.storage.Result {
        var q: usb.DiskRequest = .{ .op = op, .lba = lba, .blocks = blocks, .buffer = self.mem.phys };
        try self.b.host.submitDisk(0, &q);
        return self.b.wait(&q);
    }
};

fn plain(_: *sim.Disk) void {}
const added = "+ 0951:1666 port 1 route 0 high DataTraveler\ndisk 0: 256 x 512 Pocket Disk\n";

test "command wrapper bytes (Bulk-Only Transport table 5.1)" {
    const c = scsi.transfer(false, 0x01020304, 0x0506, 512);
    const cbw = scsi.encodeCbw(0x11223344, 2, &c);
    try testing.expectEqualSlices(u8, &([_]u8{
        'U',  'S', 'B', 'C', 0x44, 0x33, 0x22, 0x11, 0x00, 0x0c, 0x0a, 0x00, 0x80, 2, 10,
        0x28, 0,   1,   2,   3,    4,    0,    5,    6,    0,    0,    0,    0,    0, 0,
        0,
    }), &cbw);
}

test "long addresses take the 16-byte commands" {
    try testing.expectEqual(scsi.Op.read10, scsi.transfer(false, 0xffff_fff0, 16, 512).cdb[0]);
    const c = scsi.transfer(true, 0xffff_fff1, 16, 512);
    try testing.expectEqualSlices(u8, &.{ 0x8a, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xf1, 0, 0, 0, 16, 0, 0 }, &c.cdb);
    try testing.expectEqual(16, c.cdb_len);
}

test "status wrapper: only a meaningful one is believed" {
    var b = [_]u8{ 'U', 'S', 'B', 'S', 7, 0, 0, 0, 4, 0, 0, 0, 0 };
    try testing.expectEqual(4, (try scsi.decodeCsw(&b, 7, 4)).residue);
    try testing.expectError(error.Invalid, scsi.decodeCsw(&b, 7, 3)); // residue over length
    try testing.expectError(error.Invalid, scsi.decodeCsw(&b, 8, 4));
    try testing.expectError(error.Invalid, scsi.decodeCsw(b[0..12], 7, 4));
    b[12] = 1;
    try testing.expectEqual(.failed, (try scsi.decodeCsw(&b, 7, 4)).status);
    b[12] = 2;
    try testing.expectError(error.PhaseError, scsi.decodeCsw(&b, 7, 4));
    b[12] = 3;
    try testing.expectError(error.Invalid, scsi.decodeCsw(&b, 7, 4));
    b[12] = 0;
    b[3] = 'C';
    try testing.expectError(error.Invalid, scsi.decodeCsw(&b, 7, 4));
}

test "capacities" {
    try testing.expectEqual(scsi.Capacity{ .blocks = 0x100, .block_size = 512 }, try scsi.parseCapacity10(&.{ 0, 0, 0, 0xff, 0, 0, 2, 0 }));
    try testing.expectError(error.NeedLong, scsi.parseCapacity10(&.{ 0xff, 0xff, 0xff, 0xff, 0, 0, 2, 0 }));
    try testing.expectError(error.Short, scsi.parseCapacity10(&.{ 0, 0, 0, 0, 0, 0, 2 }));
    for ([_][4]u8{ .{ 0, 0, 0, 0 }, .{ 0, 0, 2, 8 }, .{ 0, 0, 1, 0 }, .{ 0xff, 0xff, 0xff, 0xff } }) |s| {
        try testing.expectError(error.Unsupported, scsi.parseCapacity10(&([_]u8{ 0, 0, 0, 1 } ++ s)));
    }
    var long: [32]u8 = @splat(0xff);
    long[8..12].* = .{ 0, 0, 2, 0 };
    try testing.expectError(error.Unsupported, scsi.parseCapacity16(&long)); // bytes past 2^64
    long[0] = 0; // 2^56 blocks of 2^9 bytes
    try testing.expectError(error.Unsupported, scsi.parseCapacity16(&long));
    long[0..2].* = .{ 0, 0x0f };
    try testing.expectEqual(1 << 52, (try scsi.parseCapacity16(&long)).blocks);
}

test "sense data, both formats" {
    const fixed = [_]u8{ 0x70, 0, 2, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0x3a, 1, 0, 0, 0, 0 };
    try testing.expectEqual(.no_medium, scsi.Sense.parse(&fixed).?.meaning());
    try testing.expectEqual(.becoming_ready, scsi.Sense.parse(fixed[0..8]).?.meaning());
    try testing.expectEqual(.write_protected, scsi.Sense.parse(&.{ 0x72, 7, 0x27, 0 }).?.meaning());
    try testing.expectEqual(null, scsi.Sense.parse(&.{ 0, 0, 0, 0 }));
    try testing.expectEqual(null, scsi.Sense.parse(&.{}));
}

test "read, write, flush; bounds and splitting" {
    var r: Rig = undefined;
    try r.init(plain);
    defer r.deinit();
    try r.b.log.expect(added);
    try testing.expectEqual(.ok, try r.io(.read, 0, 256)); // two commands
    try testing.expectEqualSlices(u8, r.memory, r.mem.bytes);
    @memset(r.mem.bytes[0..1024], 0xee);
    try testing.expectEqual(.ok, try r.io(.write, 254, 2));
    try testing.expectEqualSlices(u8, r.mem.bytes[0..1024], r.memory[254 * 512 ..]);
    try testing.expectEqual(.ok, try r.io(.flush, 0, 0));
    try testing.expectEqual(1, r.disk.flushes);
    try testing.expectError(error.OutOfRange, r.io(.read, 255, 2));
    try testing.expectError(error.OutOfRange, r.io(.read, 256, 1));
    try testing.expectError(error.OutOfRange, r.io(.read, std.math.maxInt(u64), 1));
    try testing.expectError(error.OutOfRange, r.io(.read, 0, 0));
    var q: usb.DiskRequest = .{ .op = .read, .blocks = 1 };
    try testing.expectError(error.NoDisk, r.b.host.submitDisk(1, &q));
    try testing.expectError(error.NoDisk, r.b.host.submitDisk(255, &q));
}

test "a transport that goes wrong is brought back in step, and the data is right" {
    for (std.enums.values(sim.Disk.Fault)) |f| {
        var r: Rig = undefined;
        try r.init(plain);
        defer r.deinit();
        r.disk.fault = f;
        r.disk.fault_count = 2;
        errdefer std.debug.print("fault {t}\n", .{f});
        try testing.expectEqual(.ok, try r.io(.read, 3, 100));
        try testing.expectEqualSlices(u8, r.memory[3 * 512 ..][0 .. 100 * 512], r.mem.bytes[0 .. 100 * 512]);
        const recovers = switch (f) {
            .bad_tag,
            .bad_signature,
            .short_csw,
            .huge_residue,
            .phase_error,
            // A stalled status is asked for again once; this one stalls twice.
            .silent_data,
            .stall_command,
            .stall_csw,
            => true,
            .none, .stall_data, .passed_short, .passed_residue, .recovered => false,
        };
        try testing.expectEqual(recovers, r.disk.resets > 0);
        try testing.expectEqual(1, r.b.hc.ports[1].resets);
    }
}

test "a transport beyond repair: the device is reset, and finally given up" {
    var r: Rig = undefined;
    try r.init(plain);
    defer r.deinit();
    r.disk.fault = .bad_tag;
    r.disk.fault_count = 1 << 40;
    try testing.expectEqual(.gone, try r.io(.read, 0, 1));
    r.b.run(5000);
    try testing.expectEqual(3, r.b.hc.ports[1].resets);
}

test "conditions a disk reports" {
    const Case = struct { sense: [3]u8, times: usize, result: usb.storage.Result };
    for ([_]Case{
        .{ .sense = .{ 6, 0x29, 0 }, .times = 2, .result = .ok }, // was reset
        .{ .sense = .{ 2, 4, 1 }, .times = 3, .result = .ok }, // becoming ready
        .{ .sense = .{ 0xb, 0, 0 }, .times = 8, .result = .device_error }, // aborted, always
        .{ .sense = .{ 3, 0x11, 0 }, .times = 1, .result = .medium_error },
        .{ .sense = .{ 4, 0x44, 0 }, .times = 1, .result = .device_error },
        .{ .sense = .{ 5, 0x24, 0 }, .times = 1, .result = .unsupported },
        .{ .sense = .{ 7, 0x27, 0 }, .times = 1, .result = .write_protected },
    }) |c| {
        var r: Rig = undefined;
        try r.init(plain);
        defer r.deinit();
        for (0..c.times) |_| r.disk.condition(c.sense[0], c.sense[1], c.sense[2]);
        try testing.expectEqual(c.result, try r.io(.read, 0, 1));
    }
}

/// A rig whose disk has a cache that forgets.
fn cached(r: *Rig, medium: *[256 * 512]u8) !void {
    try r.init(plain);
    @memcpy(medium, r.memory);
    r.disk.medium = medium;
}

test "a disk that was reset with writes in its cache: the flush after them does not pass" {
    var medium: [256 * 512]u8 = undefined;
    // What hears of it first makes no difference.
    for ([_]usb.storage.Operation{ .read, .write, .flush }) |first| {
        var r: Rig = undefined;
        try cached(&r, &medium);
        defer r.deinit();
        @memset(r.mem.bytes[0..512], 0xdd);
        try testing.expectEqual(.ok, try r.io(.write, 7, 1));
        r.disk.blink();
        switch (first) {
            .read => try testing.expectEqual(.ok, try r.io(.read, 9, 1)),
            // Until somebody has been told, nothing goes on top of what is missing.
            .write => for (0..2) |_| try testing.expectEqual(.device_error, try r.io(.write, 9, 1)),
            .flush => {},
        }
        try testing.expect(medium[7 * 512] != 0xdd);
        try testing.expectEqual(.device_error, try r.io(.flush, 0, 0));
        // It was told, once; from here on it is a disk like any other.
        @memset(r.mem.bytes[0..512], 0xdd);
        try testing.expectEqual(.ok, try r.io(.write, 7, 1));
        try testing.expectEqual(.ok, try r.io(.flush, 0, 0));
        try testing.expectEqual(0xdd, medium[7 * 512]);
    }
}

test "a disk that was reset with nothing in its cache: nobody is troubled" {
    var medium: [256 * 512]u8 = undefined;
    for ([_]bool{ false, true }) |wrote| {
        var r: Rig = undefined;
        try cached(&r, &medium);
        defer r.deinit();
        if (wrote) {
            try testing.expectEqual(.ok, try r.io(.write, 7, 1));
            try testing.expectEqual(.ok, try r.io(.flush, 0, 0));
        }
        for ([_]usb.storage.Operation{ .read, .flush, .write }) |op| {
            r.disk.blink();
            try testing.expectEqual(.ok, try r.io(op, 9, 1));
        }
    }
}

test "a flush that the disk gives up is not tried again: the next would pass over what is gone" {
    var medium: [256 * 512]u8 = undefined;
    for ([_][3]u8{ .{ 0xb, 0, 6 }, .{ 0, 0, 0 } }) |sense| {
        var r: Rig = undefined;
        try cached(&r, &medium);
        defer r.deinit();
        try testing.expectEqual(.ok, try r.io(.write, 7, 1));
        r.disk.condition(sense[0], sense[1], sense[2]);
        try testing.expectEqual(.device_error, try r.io(.flush, 0, 0));
        // It was told, and what comes after that is new.
        try testing.expectEqual(.ok, try r.io(.write, 7, 1));
        try testing.expectEqual(.ok, try r.io(.flush, 0, 0));
        // Nothing was in the cache.
        r.disk.condition(sense[0], sense[1], sense[2]);
        try testing.expectEqual(.ok, try r.io(.flush, 0, 0));
        // A write is sent again with its data, whatever is in the cache.
        for (0..2) |_| {
            r.disk.condition(sense[0], sense[1], sense[2]);
            try testing.expectEqual(.ok, try r.io(.write, 8, 1));
        }
        try testing.expectEqual(.ok, try r.io(.flush, 0, 0));
    }
}

test "a command lost on the bus: nothing is taken for lost but what the disk says" {
    var medium: [256 * 512]u8 = undefined;
    for ([_]usb.storage.Operation{ .read, .write, .flush }) |op| {
        for ([_]bool{ false, true }) |blinked| {
            var r: Rig = undefined;
            try cached(&r, &medium);
            defer r.deinit();
            try testing.expectEqual(.ok, try r.io(.write, 7, 1));
            if (blinked) r.disk.blink();
            r.disk.fault = .bad_tag;
            r.disk.fault_count = 1;
            const first = try r.io(op, 9, 1);
            try testing.expectEqual(0, r.disk.fault_count);
            const lost: usb.storage.Result = if (blinked) .device_error else .ok;
            // A read has nothing to do with the cache; the flush after it is told.
            try testing.expectEqual(if (op == .read) .ok else lost, first);
            if (op != .flush) try testing.expectEqual(lost, try r.io(.flush, 0, 0));
        }
    }
}

test "a flush that had not begun is tried again" {
    var medium: [256 * 512]u8 = undefined;
    // Becoming ready; the mode parameters have changed.
    for ([_][3]u8{ .{ 2, 4, 1 }, .{ 6, 0x2a, 1 } }) |sense| {
        var r: Rig = undefined;
        try cached(&r, &medium);
        defer r.deinit();
        try testing.expectEqual(.ok, try r.io(.write, 7, 1));
        r.disk.condition(sense[0], sense[1], sense[2]);
        try testing.expectEqual(.ok, try r.io(.flush, 0, 0));
    }
}

test "every flush that was waiting when the cache was lost is told" {
    var medium: [256 * 512]u8 = undefined;
    var r: Rig = undefined;
    try cached(&r, &medium);
    defer r.deinit();
    try testing.expectEqual(.ok, try r.io(.write, 7, 1));
    r.disk.blink();
    var q: [4]usb.DiskRequest = undefined;
    for (&q, [_]usb.storage.Operation{ .flush, .write, .flush, .read }) |*x, op| {
        x.* = .{ .op = op, .blocks = 1, .buffer = r.mem.phys };
        try r.b.host.submitDisk(0, x);
    }
    for (&q, [_]usb.storage.Result{ .device_error, .device_error, .device_error, .ok }) |*x, result|
        try testing.expectEqual(result, try r.b.wait(x));
}

test "a write of several commands is not whole when the disk was reset between them" {
    var medium: [256 * 512]u8 = undefined;
    var r: Rig = undefined;
    try cached(&r, &medium);
    defer r.deinit();
    // 200 blocks take two commands.
    var q: usb.DiskRequest = .{ .op = .write, .blocks = 200, .buffer = r.mem.phys };
    try r.b.host.submitDisk(0, &q);
    while (q.completed == 0) r.b.run(1);
    try testing.expectEqual(.pending, q.result);
    r.disk.blink();
    try testing.expectEqual(.device_error, try r.b.wait(&q));
    try testing.expectEqual(.device_error, try r.io(.flush, 0, 0));
}

test "an error that belongs to a write long confirmed: the flush does not pass" {
    var r: Rig = undefined;
    try r.init(plain);
    defer r.deinit();
    try testing.expectEqual(.ok, try r.io(.write, 7, 1));
    r.disk.condition(3, 0x0c, 0);
    r.disk.deferred = true;
    // The read that hears of it has nothing to do with it, and is asked for again.
    try testing.expectEqual(.ok, try r.io(.read, 9, 1));
    try testing.expectEqual(.device_error, try r.io(.flush, 0, 0));
}

test "why a command failed is not to be had: the worst is assumed of the cache" {
    for ([_]usb.storage.Operation{ .flush, .write }) |op| {
        var r: Rig = undefined;
        try r.init(plain);
        defer r.deinit();
        try testing.expectEqual(.ok, try r.io(.write, 7, 1));
        r.disk.condition(6, 0x29, 0);
        r.disk.fault = .silent_data;
        // The sense data; before it the write's own data, too.
        r.disk.fault_count = if (op == .write) 2 else 1;
        try testing.expectEqual(.device_error, try r.io(op, 9, 1));
        try testing.expectEqual(0, r.disk.fault_count);
    }
}

test "recovered, says the sense data, but the blocks never came: asked for again" {
    var r: Rig = undefined;
    try r.init(plain);
    defer r.deinit();
    r.disk.condition(1, 0x17, 0);
    @memset(r.mem.bytes[0..512], 0xee);
    try testing.expectEqual(.ok, try r.io(.read, 7, 1));
    try testing.expectEqualSlices(u8, r.memory[7 * 512 ..][0..512], r.mem.bytes[0..512]);
    // A write whose data was refused is no more done than that.
    r.disk.condition(1, 0x17, 0);
    @memset(r.mem.bytes[0..512], 0xdd);
    try testing.expectEqual(.ok, try r.io(.write, 7, 1));
    try testing.expect(std.mem.allEqual(u8, r.memory[7 * 512 ..][0..512], 0xdd));
}

test "recovered with all its blocks is done, and not asked for twice" {
    var r: Rig = undefined;
    try r.init(plain);
    defer r.deinit();
    r.disk.fault = .recovered;
    r.disk.fault_count = 1;
    const before = r.disk.commands;
    try testing.expectEqual(.ok, try r.io(.read, 7, 1));
    try testing.expectEqual(before + 2, r.disk.commands); // the read, and what went wrong
}

fn misstating(d: *sim.Disk) void {
    d.misstates = true;
}

test "a disk that takes back everything it sends, its own size too, is not believed" {
    var r: Rig = undefined;
    try r.init(misstating);
    defer r.deinit();
    try r.b.log.expect(added);
    try testing.expectEqual(.ok, try r.io(.read, 3, 200));
    try testing.expectEqualSlices(u8, r.memory[3 * 512 ..][0 .. 200 * 512], r.mem.bytes[0 .. 200 * 512]);
    @memset(r.mem.bytes[0..512], 0xdd);
    try testing.expectEqual(.ok, try r.io(.write, 7, 1));
    try testing.expect(std.mem.allEqual(u8, r.memory[7 * 512 ..][0..512], 0xdd));
    // Bytes that did not come over the wire are still missed.
    r.disk.fault = .passed_short;
    r.disk.fault_count = 1;
    const before = r.disk.commands;
    try testing.expectEqual(.ok, try r.io(.read, 3, 8));
    try testing.expectEqual(before + 2, r.disk.commands);
    try testing.expectEqualSlices(u8, r.memory[3 * 512 ..][0 .. 8 * 512], r.mem.bytes[0 .. 8 * 512]);
}

test "an INQUIRY that is taken back does not make the disk's other answers better" {
    var r: Rig = undefined;
    try r.init(struct {
        fn f(d: *sim.Disk) void {
            d.fault = .passed_residue;
            d.fault_count = 1;
        }
    }.f);
    defer r.deinit();
    try r.b.log.expect(added);
    r.disk.fault_count = 1;
    const before = r.disk.commands;
    try testing.expectEqual(.ok, try r.io(.read, 7, 1));
    try testing.expectEqual(before + 2, r.disk.commands);
}

test "blocks the status takes back were not read" {
    var r: Rig = undefined;
    try r.init(plain);
    defer r.deinit();
    r.disk.fault = .passed_residue;
    r.disk.fault_count = 1;
    const before = r.disk.commands;
    try testing.expectEqual(.ok, try r.io(.read, 7, 1));
    try testing.expectEqual(before + 2, r.disk.commands); // asked for again
}

test "the pipes are started over after reset recovery, when the controller has time" {
    var r: Rig = undefined;
    try r.init(plain);
    defer r.deinit();
    r.disk.fault = .phase_error;
    r.disk.fault_count = 1;
    r.b.hc.busy_restarts = 3;
    try testing.expectEqual(.ok, try r.io(.read, 7, 1));
    try testing.expectEqual(1, r.b.hc.restarts);
}

test "an absurd number of units is taken for one" {
    var r: Rig = undefined;
    try r.init(struct {
        fn f(d: *sim.Disk) void {
            d.max_lun_stalls = false;
            d.max_lun = 200;
        }
    }.f);
    defer r.deinit();
    r.b.run(500);
    try r.b.log.expect(added);
}

test "a disk that is never ready is left alone after a while" {
    var r: Rig = undefined;
    try r.init(struct {
        fn f(d: *sim.Disk) void {
            d.always = .{ 2, 4, 1 };
        }
    }.f);
    defer r.deinit();
    r.b.run(35_000);
    const asked = r.disk.commands;
    r.b.run(5_000);
    try testing.expectEqual(asked, r.disk.commands);
}

test "coming up: slow, stopped, empty, protected, optical, absurd" {
    const S = struct {
        fn slow(d: *sim.Disk) void {
            d.condition(6, 0x28, 0);
            d.condition(2, 4, 1);
            d.condition(2, 4, 2); // stopped: START UNIT follows
        }
        fn protected(d: *sim.Disk) void {
            d.protected = true;
        }
        fn optical(d: *sim.Disk) void {
            d.device_type = 5;
            d.block_size = 2048;
        }
        fn odd(d: *sim.Disk) void {
            d.block_size = 520;
        }
        fn printer(d: *sim.Disk) void {
            d.device_type = 2;
        }
        fn huge(d: *sim.Disk) void {
            d.last_block = 0xffffffff;
            d.capacity16 = 0x1_2345_6789;
        }
        fn empty(d: *sim.Disk) void {
            for (0..3) |_| d.condition(2, 0x3a, 0);
        }
    };
    const cases = .{
        .{ S.slow, 1000, "disk 0: 256 x 512 Pocket Disk\n" },
        .{ S.protected, 0, "disk 0: 256 x 512 ro Pocket Disk\n" },
        .{ S.optical, 0, "disk 0: 64 x 2048 ro Pocket Disk\n" },
        .{ S.odd, 0, "" },
        .{ S.printer, 0, "" },
        .{ S.huge, 0, "disk 0: 4886718346 x 512 Pocket Disk\n" },
        .{ S.empty, 7000, "disk 0: 256 x 512 Pocket Disk\n" }, // a card goes in after a while
    };
    inline for (cases) |c| {
        var r: Rig = undefined;
        try r.init(c[0]);
        defer r.deinit();
        r.b.run(c[1]);
        try r.b.log.expect("+ 0951:1666 port 1 route 0 high DataTraveler\n" ++ c[2]);
    }
    var r: Rig = undefined;
    try r.init(S.huge);
    defer r.deinit();
    r.memory[(0x1_2345_6789 % 256) * 512] = 0x77;
    try testing.expectEqual(.ok, try r.io(.read, 0x1_2345_6789, 1));
    try testing.expectEqual(0x77, r.mem.bytes[0]);
    try testing.expectError(error.OutOfRange, r.io(.read, 0x1_2345_678a, 1));
    var p: Rig = undefined;
    try p.init(S.protected);
    defer p.deinit();
    try testing.expectError(error.WriteProtected, p.io(.write, 0, 1));
}

test "the medium changes under a queue of requests" {
    var r: Rig = undefined;
    try r.init(plain);
    defer r.deinit();
    r.b.log.text.clearRetainingCapacity();
    r.disk.condition(6, 0x28, 0);
    var q: [3]usb.DiskRequest = @splat(.{ .op = .read, .blocks = 1, .buffer = r.mem.phys });
    for (&q) |*x| try r.b.host.submitDisk(0, x);
    r.b.run(300);
    for (q) |x| try testing.expectEqual(.no_medium, x.result);
    try r.b.log.expect("disk 0 gone\ndisk 0: 256 x 512 Pocket Disk\n");
}

test "pulled out with requests queued: each comes back once" {
    var r: Rig = undefined;
    try r.init(plain);
    defer r.deinit();
    const S = struct {
        var calls: usize = 0;
        fn done(_: *usb.DiskRequest) void {
            calls += 1;
        }
    };
    S.calls = 0;
    var q: [5]usb.DiskRequest = @splat(.{ .op = .read, .blocks = 200, .buffer = r.mem.phys, .done = S.done });
    for (&q) |*x| try r.b.host.submitDisk(0, x);
    _ = r.b.host.poll();
    r.b.hc.plug(1, null);
    r.b.run(5);
    try testing.expectEqual(5, S.calls);
    for (q) |x| try testing.expectEqual(.gone, x.result);
}

test "several units on one device" {
    var r: Rig = undefined;
    try r.init(struct {
        fn f(d: *sim.Disk) void {
            d.max_lun_stalls = false;
            d.max_lun = 3;
        }
    }.f);
    defer r.deinit();
    r.b.run(200);
    for (0..4) |i| try testing.expect(r.b.log.disks[i] != null);
    try testing.expect(r.b.log.disks[4] == null);
}

test "hostile: status wrappers, sense, inquiry and capacity bytes" {
    var prng: std.Random.DefaultPrng = .init(0x7363_7369);
    const rand = prng.random();
    for (0..100_000) |_| {
        var b: [40]u8 = undefined;
        rand.bytes(&b);
        if (rand.boolean()) b[0..4].* = "USBS".*;
        const s = b[0..rand.uintAtMost(usize, 40)];
        const length = rand.int(u32);
        if (scsi.decodeCsw(s, std.mem.readInt(u32, b[4..8], .little), length)) |c| try testing.expect(c.residue <= length) else |_| {}
        if (scsi.Sense.parse(s)) |x| _ = x.meaning();
        if (scsi.Inquiry.parse(s)) |i| for (i.vendor[0..i.vendor_len]) |c| try testing.expect(c >= 0x20 and c < 0x7f);
        if (scsi.parseCapacity10(s)) |c| try testing.expect(c.blocks > 0) else |_| {}
        if (scsi.parseCapacity16(s)) |c| _ = try std.math.mul(u64, c.blocks, c.block_size) else |_| {}
        _ = scsi.writeProtected(s);
    }
}
