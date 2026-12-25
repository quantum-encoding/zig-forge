const std = @import("std");
const zlog = @import("zlog");
const sim = @import("sim_disk.zig");
const support = @import("test_support.zig");
const entry = zlog.entry;
const ingest = zlog.ingest;
const testing = std.testing;
const eqs = testing.expectEqualStrings;

const sec = std.time.ns_per_s;

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    disk: sim.SimDisk,
    log: *zlog.Log,
    in: *zlog.Ingest,
    now: ingest.Now = .{ .realtime = 1_700_000_000 * sec, .monotonic = 100 * sec },

    fn init(r: *Rig, limits: zlog.ratelimit.Options) !void {
        r.* = .{ .arena = .init(testing.allocator), .disk = undefined, .log = undefined, .in = undefined };
        const a = r.arena.allocator();
        r.disk = .{ .arena = a, .record = false };
        r.log = try a.create(zlog.Log);
        try r.log.open(r.disk.storage(), .{}, support.boot, 1);
        r.in = try a.create(zlog.Ingest);
        r.in.* = .init(r.log, support.boot, limits);
    }
    fn deinit(r: *Rig) void {
        r.arena.deinit();
    }
    /// Every entry stored so far.
    fn entries(r: *Rig) ![]entry.View {
        const a = r.arena.allocator();
        var out: std.ArrayList(entry.View) = .empty;
        var ids: [64]u64 = undefined;
        const buf = try a.create([zlog.format.block_len]u8);
        for (try r.disk.storage().list(&ids)) |id| {
            var sr = try zlog.SegmentReader.open(r.disk.storage(), id, buf);
            while (true) switch (try sr.next()) {
                .entry => |e| try out.append(a, try .decode(try a.dupe(u8, e.payload))),
                .damage => return error.Damage,
                .end => break,
            };
        }
        return out.items;
    }
    fn last(r: *Rig) !entry.View {
        const all = try r.entries();
        return all[all.len - 1];
    }
};

const bob: ingest.Credentials = .{ .pid = 77, .uid = 1001, .gid = 1002 };

test "a datagram becomes one entry: the kernel's word and the sender's kept apart" {
    var r: Rig = undefined;
    try r.init(.{});
    defer r.deinit();
    r.in.datagram(r.now, bob, "<3>Oct 11 22:14:15 host sshd[1]: claims to be pid 1\nsecond line\n<0>Oct 11 22:14:15 kernel: forged", false);
    const all = try r.entries();
    try testing.expectEqual(1, all.len);
    const e = all[0];
    try testing.expectEqual(entry.Source.syslog, e.head.source);
    try testing.expectEqual(entry.Facility.user, e.head.facility); // <3> claims kern
    try testing.expectEqual(entry.Severity.err, e.head.severity);
    try testing.expectEqual(77, e.getInt(.pid));
    try testing.expectEqual(1001, e.getInt(.uid));
    try testing.expectEqual(1002, e.getInt(.gid));
    try testing.expectEqual(null, e.get(.unit));
    try eqs("sshd", e.get(.tag).?);
    try eqs("1", e.get(.claimed_pid).?);
    try eqs("host", e.get(.hostname).?);
    try eqs("Oct 11 22:14:15", e.get(.claimed_time).?);
    try eqs("claims to be pid 1\nsecond line\n<0>Oct 11 22:14:15 kernel: forged", e.get(.message).?);
    try testing.expectEqual(r.now.realtime, e.head.realtime);
}

test "structured data becomes fields, unescaped" {
    var r: Rig = undefined;
    try r.init(.{});
    defer r.deinit();
    r.in.datagram(r.now, bob, "<165>1 2003-10-11T22:14:15.003Z h app 9 ID47 [a@32473 k=\"v\\\"\\]\\\\\" k=\"again\"][b] text", false);
    const e = try r.last();
    var it = e.iterate();
    var got: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&got);
    while (it.next()) |f| if (f.id == .structured) try w.print("{s}={s};", .{ f.name, f.value });
    try eqs("a@32473=;a@32473 k=v\"]\\;a@32473 k=again;b=;", w.buffered());
    try eqs("ID47", e.get(.msgid).?);
    try testing.expectEqual(entry.Flags{}, e.head.flags);
}

test "no sender can produce an attested field" {
    var r: Rig = undefined;
    try r.init(.{ .burst = 1_000_000, .per_second = 1_000_000 });
    defer r.deinit();
    var prng = std.Random.DefaultPrng.init(4);
    const rng = prng.random();
    const seed = "<165>1 2003-10-11T22:14:15.003Z h app 9 ID47 [unit@1 _UNIT=\"zinit\" uid=\"0\"] unit=zinit\x10\x00\x05\x00\x00\x00zinit";
    var b: [seed.len]u8 = undefined;
    for (0..20_000) |_| {
        b = seed.*;
        for (0..rng.uintLessThan(usize, 5)) |_| b[rng.uintLessThan(usize, b.len)] = rng.int(u8);
        r.in.datagram(r.now, bob, b[0..rng.intRangeAtMost(usize, 1, b.len)], false);
    }
    for (try r.entries()) |e| {
        try testing.expectEqual(null, e.get(.unit));
        try testing.expectEqual(1001, e.getInt(.uid));
        try testing.expectEqual(77, e.getInt(.pid));
        try testing.expectEqual(entry.Source.syslog, e.head.source);
        try testing.expect(e.head.facility != .kern);
    }
}

test "a registered process's datagrams carry its unit until it is removed" {
    var r: Rig = undefined;
    try r.init(.{});
    defer r.deinit();
    const reg = ingest.Registration.parse("ZLOGD1 unit=web@1.service pid=77").?;
    r.in.addUnit(reg.pid, reg.unit);
    r.in.datagram(r.now, bob, "<14>a: x", false);
    try eqs("web@1.service", (try r.last()).get(.unit).?);
    r.in.datagram(r.now, .{ .pid = 78, .uid = 0, .gid = 0 }, "<14>a: x", false);
    try testing.expectEqual(null, (try r.last()).get(.unit));
    r.in.removeUnit(77);
    r.in.datagram(r.now, bob, "<14>a: x", false);
    try testing.expectEqual(null, (try r.last()).get(.unit));
}

test "registration lines" {
    for ([_][]const u8{
        "",                      "ZLOGD1",                "ZLOGD1 unit=a",        "ZLOGD1 unit= pid=1",  "ZLOGD1 unit=a pid=",   "ZLOGD1 unit=a pid=-1",    "ZLOGD1 unit=a pid=99999999999",
        "ZLOGD1 unit=a pid=1 x", "ZLOGD1 unit=a/b pid=1", "ZLOGD1 unit=.a pid=1", "ZLOGD2 unit=a pid=1", "ZLOGD1  unit=a pid=1", "ZLOGD1 unit=a\x00 pid=1",
    }) |bad| try testing.expect(ingest.Registration.parse(bad) == null);
    try testing.expectEqual(4294967295, ingest.Registration.parse("ZLOGD1 unit=a pid=4294967295").?.pid);
}

test "kernel records: source, time of the event, dictionary, gaps, no repeats" {
    var r: Rig = undefined;
    try r.init(.{});
    defer r.deinit();
    r.in.kernel(r.now, "7,160,424069,-;pci_root PNP0A03:00: host \\x0abridge\n SUBSYSTEM=acpi\n DEVICE=+acpi:PNP0A03:00\n");
    const e = try r.last();
    try testing.expectEqual(entry.Source.kernel, e.head.source);
    try testing.expectEqual(424069_000, e.head.monotonic);
    try testing.expectEqual(r.now.realtime - (100 * sec - 424069_000), e.head.realtime);
    try eqs("pci_root PNP0A03:00: host \nbridge", e.get(.message).?);
    try eqs("acpi", e.get(.kernel_dict).?);
    try testing.expectEqual(160, e.getInt(.kernel_seq));
    // Written to /dev/kmsg by a process: not the kernel's word.
    r.in.kernel(r.now, "30,161,5690716,-;udevd[80]: starting version 181\n");
    try testing.expectEqual(entry.Source.kmsg, (try r.last()).head.source);
    // Read again after a restart: skipped.
    r.in.kernel(r.now, "30,161,5690716,-;udevd[80]: starting version 181\n");
    try testing.expectEqual(2, (try r.entries()).len);
    // Records 162 to 170 are gone.
    r.in.kernel(r.now, "6,171,5690717,-;later\n");
    const all = try r.entries();
    try testing.expectEqual(4, all.len);
    try eqs("9 kernel messages were overwritten before they could be read", all[2].get(.message).?);
    var ids: [8]u64 = undefined;
    var buf: [zlog.format.block_len]u8 = undefined;
    const st = r.disk.storage();
    try testing.expectEqual(171, try ingest.lastKernelSeq(st, try st.list(&ids), support.boot, &buf));
    try testing.expectEqual(null, try ingest.lastKernelSeq(st, try st.list(&ids), @splat(1), &buf));
}

test "kernel records: injected priorities, records that are too long, and a flood" {
    var r: Rig = undefined;
    try r.init(.{ .burst = 20, .per_second = 1 });
    defer r.deinit();
    // The kernel masks the priority a process writes to 8 bits plus facility; anything may be there.
    r.in.kernel(r.now, "4294967295,1,5,-;x\n");
    try testing.expectEqual(entry.Facility.local7, (try r.last()).head.facility);
    try testing.expectEqual(entry.Source.kmsg, (try r.last()).head.source);
    const long = "6,2,5,-;" ++ @as([8192]u8, @splat('y'));
    r.in.kernel(r.now, long);
    r.in.kernel(r.now, long[0..8192]);
    try testing.expectEqual(8192 - 8, (try r.last()).get(.message).?.len);
    try testing.expectEqual(2, (try r.entries()).len);
    var b: [40]u8 = undefined;
    for (3..100) |i| r.in.kernel(r.now, try std.fmt.bufPrint(&b, "6,{d},5,-;x\n", .{i}));
    // 1 and 9 units of 20 were used.
    try testing.expectEqual(2 + 10, (try r.entries()).len);
    r.in.tick(r.now, true);
    try eqs("87 kernel messages were dropped by the rate limit", (try r.last()).get(.message).?);
}

test "unit names" {
    const longest: [64]u8 = @splat('u');
    for ([_][]const u8{ "web", "getty@tty1.service", "a:b-c_d.e", &longest }) |good| try testing.expect(entry.validUnit(good));
    for ([_][]const u8{ "", ".web", "-web", "a b", "a/b", "a\n", "\xc3\xa4", &(longest ++ "u".*) }) |bad| try testing.expect(!entry.validUnit(bad));
}

const Lines = struct {
    out: std.ArrayList(u8) = .empty,
    fn emit(l: *Lines, line: []const u8, partial: bool) void {
        l.out.appendSlice(testing.allocator, line) catch @panic("oom");
        l.out.appendSlice(testing.allocator, if (partial) "~" else "|") catch @panic("oom");
    }
};

test "output lines: any split of the stream gives the same lines" {
    const text = "one\n\ntwo\r\n<3>three\x00x\nno newline at the end";
    for (1..text.len) |step| {
        var l: Lines = .{};
        defer l.out.deinit(testing.allocator);
        var s: ingest.LineSplitter = .{};
        var i: usize = 0;
        while (i < text.len) : (i += step) s.feed(text[i..@min(i + step, text.len)], &l, Lines.emit);
        s.finish(&l, Lines.emit);
        try eqs("one|two\r|<3>three\x00x|no newline at the end|", l.out.items);
    }
}

test "output lines longer than the limit come in marked pieces" {
    const max = ingest.LineSplitter.max_line;
    for ([_]usize{ max - 1, max, max + 1, 2 * max, 2 * max + 5 }) |n| for ([_]usize{ 100, 8192, 100_000 }) |step| {
        const text = try testing.allocator.alloc(u8, n + 1);
        defer testing.allocator.free(text);
        @memset(text, 'x');
        text[n] = '\n';
        var l: Lines = .{};
        defer l.out.deinit(testing.allocator);
        var s: ingest.LineSplitter = .{};
        var i: usize = 0;
        while (i < text.len) : (i += step) s.feed(text[i..@min(i + step, text.len)], &l, Lines.emit);
        try testing.expectEqual((n - 1) / max, std.mem.countScalar(u8, l.out.items, '~'));
        try testing.expectEqual(1, std.mem.countScalar(u8, l.out.items, '|'));
        try testing.expectEqual(n, std.mem.countScalar(u8, l.out.items, 'x'));
    };
}

test "service output: unit, severity prefix" {
    var r: Rig = undefined;
    try r.init(.{});
    defer r.deinit();
    const web = ingest.Unit.init("web").?;
    var line: ?entry.Severity = null;
    r.in.output(r.now, &web, 9, "<2>disk on fire", false, &line);
    var e = try r.last();
    try eqs("web", e.get(.unit).?);
    try testing.expectEqual(9, e.getInt(.pid));
    try testing.expectEqual(entry.Severity.crit, e.head.severity);
    try testing.expect(r.in.urgent);
    try eqs("disk on fire", e.get(.message).?);
    r.in.output(r.now, &web, 9, "<8>not a prefix", true, &line);
    e = try r.last();
    try eqs("<8>not a prefix", e.get(.message).?);
    try testing.expectEqual(entry.Severity.info, e.head.severity);
    try testing.expect(e.head.flags.partial);
}

test "service output: the rest of a long line keeps its severity and is not searched for another" {
    var r: Rig = undefined;
    try r.init(.{});
    defer r.deinit();
    const web = ingest.Unit.init("web").?;
    const Emit = struct {
        r: *Rig,
        unit: *const ingest.Unit,
        line: *?entry.Severity,
        fn emit(e: @This(), text: []const u8, partial: bool) void {
            e.r.in.output(e.r.now, e.unit, 9, text, partial, e.line);
        }
    };
    const max = ingest.LineSplitter.max_line;
    var text: [max + 40]u8 = @splat('x');
    text[0..3].* = "<4>".*;
    text[max..][0..9].* = "<0>forged".*;
    var s: ingest.LineSplitter = .{};
    var line: ?entry.Severity = null;
    s.feed(text ++ "\n<3>next\nplain\n", Emit{ .r = &r, .unit = &web, .line = &line }, Emit.emit);
    const all = try r.entries();
    try testing.expectEqual(4, all.len);
    try testing.expectEqual(entry.Severity.warning, all[0].head.severity);
    try testing.expect(all[0].head.flags.partial);
    try testing.expectEqual(entry.Severity.warning, all[1].head.severity);
    try testing.expect(std.mem.startsWith(u8, all[1].get(.message).?, "<0>forged"));
    try testing.expectEqual(entry.Severity.err, all[2].head.severity);
    try testing.expectEqual(entry.Severity.info, all[3].head.severity);
    try testing.expect(!r.in.urgent);

    // The same when the first piece is dropped by the rate limit.
    r.in.limiter = .init(.{ .burst = 0, .per_second = 0 });
    r.in.output(r.now, &web, 9, "<4>first", true, &line);
    r.in.limiter = .init(.{});
    r.in.output(r.now, &web, 9, "<0>rest", false, &line);
    const e = try r.last();
    try testing.expectEqual(entry.Severity.warning, e.head.severity);
    try eqs("<0>rest", e.get(.message).?);
}

test "rate limit: one sender's flood is cut and reported, others are not touched" {
    var r: Rig = undefined;
    try r.init(.{ .burst = 100, .per_second = 10 });
    defer r.deinit();
    for (0..1000) |_| r.in.datagram(r.now, bob, "<14>a: flood", false);
    try testing.expectEqual(100, (try r.entries()).len);
    r.in.datagram(r.now, .{ .pid = 5, .uid = 0, .gid = 0 }, "<14>b: fine", false);
    try testing.expectEqual(101, (try r.entries()).len);
    // Another process of the same user is the same sender.
    r.in.datagram(r.now, .{ .pid = 6, .uid = 1001, .gid = 9 }, "<14>a: flood", false);
    try testing.expectEqual(101, (try r.entries()).len);
    r.in.tick(r.now, false);
    try testing.expectEqual(101, (try r.entries()).len);
    r.now.monotonic += 5 * sec;
    try testing.expect(r.in.needsTick());
    r.in.tick(r.now, false);
    try eqs("901 messages from uid 1001 were dropped by the rate limit", (try r.last()).get(.message).?);
    try testing.expect(!r.in.needsTick());
    // 5 seconds gave back 50.
    for (0..100) |_| r.in.datagram(r.now, bob, "<14>a: flood", false);
    try testing.expectEqual(152, (try r.entries()).len);
}

test "rate limit: large messages cost more" {
    var r: Rig = undefined;
    try r.init(.{ .burst = 100, .per_second = 1 });
    defer r.deinit();
    const big: [30 * 1024]u8 = @splat('x');
    for (0..100) |_| r.in.datagram(r.now, bob, &big, false);
    try testing.expectEqual(3, (try r.entries()).len);
}

test "rate limit: more senders than the table holds" {
    var l = zlog.ratelimit.Limiter.init(.{ .burst = 10, .per_second = 1 });
    const T = zlog.ratelimit.Limiter;
    // Everyone in the table is mid-bucket, so the rest share one.
    for (0..T.table_len) |i| try testing.expect(l.allow(.{ .kind = .user, .id = i }, 5, 0));
    var allowed: usize = 0;
    for (0..1000) |i| allowed += @intFromBool(l.allow(.{ .kind = .user, .id = 10_000 + i }, 1, 0));
    try testing.expectEqual(10, allowed);
    try testing.expectEqual(990, l.report(0, true).?.entries);
    // Later the idle ones make room.
    try testing.expect(l.allow(.{ .kind = .user, .id = 5_000_000 }, 10, 60 * sec));
    try testing.expect(l.allow(.{ .kind = .user, .id = 5_000_001 }, 10, 60 * sec));
}

test "rate limit: frequent small steps of time still refill" {
    var l = zlog.ratelimit.Limiter.init(.{ .burst = 10, .per_second = 1 });
    const k: zlog.ratelimit.Key = .{ .kind = .user, .id = 1 };
    try testing.expect(l.allow(k, 10, 0));
    var got: usize = 0;
    for (1..100_001) |i| got += @intFromBool(l.allow(k, 1, i * 100_000)); // 10 s in 0.1 ms steps
    try testing.expect(got >= 9 and got <= 10);
}

test "sizes: a huge message is cut, a hostile number of fields is dropped, both flagged" {
    var r: Rig = undefined;
    try r.init(.{});
    defer r.deinit();
    const big: [60_000]u8 = @splat('x');
    r.in.datagram(r.now, bob, &big, false);
    var e = try r.last();
    try testing.expect(e.head.flags.truncated and e.head.flags.unparsed);
    try testing.expectEqual(entry.max_message, e.get(.message).?.len);

    var b: [60_000]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    try w.writeAll("<14>1 - - - - - ");
    for (0..4000) |i| try w.print("[e{d} a=\"b\"]", .{i});
    try w.writeAll(" the text");
    r.in.datagram(r.now, bob, w.buffered(), false);
    e = try r.last();
    try testing.expect(e.head.flags.fields_dropped);
    try eqs("the text", e.get(.message).?);

    w = .fixed(&b);
    try w.writeAll("<14>1 - - - - - [e a=\"");
    try w.splatByteAll('y', 50_000);
    try w.writeAll("\" c=\"d\"] the text");
    r.in.datagram(r.now, bob, w.buffered(), false);
    e = try r.last();
    try testing.expect(e.head.flags.fields_dropped);
    try eqs("the text", e.get(.message).?);
}

test "entries lost to a full disk are counted and reported once there is room" {
    var r: Rig = undefined;
    try r.init(.{});
    defer r.deinit();
    r.in.datagram(r.now, bob, "<14>a: before", false);
    r.disk.capacity = 0;
    for (0..7) |_| r.in.datagram(r.now, bob, "<14>a: lost", false);
    r.in.tick(r.now, false);
    try testing.expectEqual(7, r.in.lost);
    r.disk.capacity = std.math.maxInt(u64);
    r.in.tick(r.now, false);
    const all = try r.entries();
    try testing.expectEqual(2, all.len);
    try eqs("7 messages were lost: writing to the log failed", all[1].get(.message).?);
    try testing.expect(!r.in.needsTick());
}

test "fuzz: anything received leaves a log that verifies" {
    var r: Rig = undefined;
    try r.init(.{ .burst = 4_000_000_000, .per_second = 4_000_000_000 });
    defer r.deinit();
    var prng = std.Random.DefaultPrng.init(21);
    const rng = prng.random();
    var b: [2000]u8 = undefined;
    const web = ingest.Unit.init("web").?;
    var line: ?entry.Severity = null;
    var seq: u64 = 0;
    for (0..20_000) |_| {
        const n = rng.uintLessThan(usize, if (rng.uintLessThan(u8, 20) == 0) b.len else 60);
        for (b[0..n]) |*c| c.* = if (rng.boolean()) rng.int(u8) else "<1>[a=\"b\"]- :\\\n;,"[rng.uintLessThan(usize, 17)];
        switch (rng.uintLessThan(u8, 3)) {
            0 => r.in.datagram(r.now, bob, b[0..n], rng.boolean()),
            1 => {
                seq += 1;
                var k: [2100]u8 = undefined;
                r.in.kernel(r.now, try std.fmt.bufPrint(&k, "{d},{d},5,-;{s}", .{ rng.int(u8), seq, b[0..n] }));
            },
            else => r.in.output(r.now, &web, 1, b[0..n], false, &line),
        }
    }
    try testing.expectEqual(0, r.in.lost);
    var c: support.Counts = .{};
    const rep = try support.verify(&r.disk, &c, null);
    try testing.expectEqual(support.Counts{}, c);
    try testing.expect(rep.entries > 19_000);
}
