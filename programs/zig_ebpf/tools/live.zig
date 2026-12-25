//! live OBJECT: loads vectors/objects/live.bpf.o into the running kernel, attaches each
//! program, and sees whether it does what it should and stops when it is detached (Linux,
//! root). Everything on the network happens in a network namespace of its own.

const std = @import("std");
const ebpf = @import("zig_ebpf");
const l = ebpf.linux;
const attach = ebpf.attach;
const linux = std.os.linux;
const Fd = l.Fd;

var failed: u32 = 0;

fn expect(ok: bool, what: []const u8) void {
    std.debug.print("{s}  {s}\n", .{ if (ok) "ok    " else "FAILED", what });
    failed += @intFromBool(!ok);
}

const loopback = 1;

fn address(port: u16) linux.sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
}

const Net = struct {
    out: Fd,

    fn up() !Net {
        const s: Fd = @intCast(try l.sys(linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0)));
        // struct ifreq with SIOCSIFFLAGS, IFF_UP
        var request: [40]u8 align(8) = @splat(0);
        @memcpy(request[0..2], "lo");
        request[16] = 1;
        _ = try l.sys(linux.ioctl(s, 0x8914, @intFromPtr(&request)));
        return .{ .out = s };
    }

    /// Whether a packet to this port comes back.
    fn arrives(n: Net, port: u16) !bool {
        const in: Fd = @intCast(try l.sys(linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0)));
        defer l.close(in);
        const a = address(port);
        _ = try l.sys(linux.bind(in, @ptrCast(&a), @sizeOf(@TypeOf(a))));
        // A program at the way out can make this fail.
        _ = linux.sendto(n.out, "hello", 5, 0, @ptrCast(&a), @sizeOf(@TypeOf(a)));
        var p = [1]linux.pollfd{.{ .fd = in, .events = linux.POLL.IN, .revents = 0 }};
        return try l.sys(linux.poll(&p, 1, 100)) == 1;
    }

    fn drops(n: Net, k: *const ebpf.loader.Loaded, port: u16, counter: u32, what: []const u8) !void {
        const before = try sum(k, counter);
        const gone = !try n.arrives(port);
        const others = try n.arrives(port - 100);
        expect(gone and others and try sum(k, counter) == before + 1, what);
    }
};

fn sum(k: *const ebpf.loader.Loaded, which: u32) !u64 {
    const m = k.map("dropped").?;
    var buf: [8 * 512]u8 = undefined;
    if (!try m.lookup(std.mem.asBytes(&which), buf[0..m.value_size])) return error.NoEntry;
    var n: u64 = 0;
    var at: usize = 0;
    while (at < m.value_size) : (at += 8) n += std.mem.readInt(u64, buf[at..][0..8], .little);
    return n;
}

const Event = extern struct { kind: u32, pid: u32, value: u64 };

fn getpgid(pid: u32) u64 {
    return linux.syscall1(.getpgid, pid);
}

fn report(ring: *attach.RingBuffer, kind: u32, value: u64, what: []const u8) !void {
    _ = getpgid(0x1234_5678 >> 8);
    _ = getpgid(0);
    var seen: u32 = 0;
    var right: u32 = 0;
    while (try ring.wait(100)) while (ring.next()) |r| {
        const e = std.mem.bytesToValue(Event, r[0..16]);
        seen += 1;
        right += @intFromBool(e.kind == kind and e.pid == linux.getpid() and (e.value == value or value == any));
    };
    expect(seen == 2 and right >= 1, what);
}
const any = 0xffff_ffff_ffff;

pub fn main(init: std.process.Init.Minimal) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const gpa = arena.allocator();
    var args = init.args.iterate();
    _ = args.next();
    const path = args.next() orelse return error.Usage;
    const file: Fd = @intCast(try l.sys(linux.open(path, .{ .CLOEXEC = true }, 0)));
    const bytes = try gpa.alloc(u8, 1 << 20);
    const len = try l.sys(linux.read(file, bytes.ptr, bytes.len));

    var why: ebpf.object.Report = .{};
    var object = ebpf.Object.open(gpa, bytes[0..len], &why) catch |e| {
        std.debug.print("{s}: {s}\n", .{ why.name, why.problem.text() });
        return e;
    };
    const pid: u32 = @intCast(linux.getpid());
    object.map(".rodata").?.data = std.mem.asBytes(&pid);
    var log: l.Log = .{ .buf = try gpa.alloc(u8, 1 << 20) };
    var k = ebpf.loader.Loaded.load(gpa, &object, .{ .log = &log, .report = &why }) catch |e| {
        std.debug.print("{t}\n{s}{s} {s}\n", .{ e, log.text(), why.name, if (why.name.len != 0) why.problem.text() else "" });
        return e;
    };
    defer k.close(gpa);
    expect(true, "all programs load");
    if (k.map(".rodata").?.update(&.{ 0, 0, 0, 0 }, std.mem.asBytes(&pid), .any)) expect(false, "constants are frozen") else |e| expect(e == error.PermissionDenied, "constants are frozen");

    const new_network = 0x4000_0000;
    _ = try l.sys(linux.unshare(new_network));
    const net = try Net.up();
    expect(try net.arrives(9999), "packets arrive without a program");

    {
        const link = try k.attachProgram("on_xdp", .{ .interface = loopback });
        try net.drops(&k, 9999, 0, "xdp");
        // The other program lets everything pass.
        var b: ebpf.Builder = .init(gpa);
        b.op(.{ .alu = .{ .wide = true, .op = .mov, .dst = .r0, .src = .{ .imm = 2 } } });
        b.op(.exit);
        const pass: l.Prog = try .load(gpa, try b.finish(), &.{}, .{ .type = .xdp, .attach_type = 37 }, null);
        defer pass.close();
        try link.update(pass);
        expect(try net.arrives(9999), "xdp, with the program replaced");
        link.close();
    }
    for ([_][]const u8{ "on_ingress", "on_egress" }, 1..) |name, i| {
        const port: u16 = @intCast(9999 - i);
        const link = k.attachProgram(name, .{ .interface = loopback }) catch |e| {
            std.debug.print("       {s}: {t} (needs Linux 6.6)\n", .{ name, e });
            continue;
        };
        try net.drops(&k, port, @intCast(i), name);
        link.close();
        expect(try net.arrives(port), "    and detached");
    }
    for ([_]attach.Direction{ .ingress, .egress }) |d| {
        const c: attach.Classifier = .{ .interface = loopback, .direction = d };
        try c.add(k.program("on_tc").?);
        try net.drops(&k, 9996, 3, if (d == .ingress) "tc filter, ingress" else "tc filter, egress");
        if (c.add(k.program("on_tc").?)) expect(false, "    not twice") else |e| expect(e == error.Exists, "    not twice");
        try c.delete();
        expect(try net.arrives(9996), "    and deleted");
    }
    {
        const dir = "/sys/fs/cgroup/zig_ebpf_live";
        _ = linux.mkdir(dir, 0o755);
        const group: Fd = @intCast(try l.sys(linux.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true }, 0)));
        try join(dir ++ "/cgroup.procs");
        defer {
            join("/sys/fs/cgroup/cgroup.procs") catch {};
            _ = linux.rmdir(dir);
        }
        const link = try k.attachProgram("on_cgroup", .{ .cgroup = group });
        // A socket belongs to the cgroup it was made in.
        const inside = try Net.up();
        try inside.drops(&k, 9995, 4, "cgroup, packets");
        link.close();
        expect(try inside.arrives(9995), "    and detached");
        const link2 = try k.attachProgram("on_connect", .{ .cgroup = group });
        const refused = address(9994);
        const allowed = address(9993);
        const s: Fd = @intCast(try l.sys(linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0)));
        expect(linux.errno(linux.connect(s, @ptrCast(&refused), 16)) == .PERM and linux.errno(linux.connect(s, @ptrCast(&allowed), 16)) == .SUCCESS, "cgroup, connect");
        link2.close();
        expect(linux.errno(linux.connect(s, @ptrCast(&refused), 16)) == .SUCCESS, "    and detached");
    }

    var ring: attach.RingBuffer = try .init(k.map("events").?);
    defer ring.deinit();
    const own_group = getpgid(0);
    for (
        [_][]const u8{ "on_tracepoint", "on_raw", "on_entry", "on_return" },
        [_]u64{ 0x123456, pid, 0x123456, own_group },
        1..,
    ) |name, value, kind| {
        const link = try k.attachProgram(name, .{});
        try report(&ring, @intCast(kind), value, name);
        link.close();
        _ = getpgid(0);
        expect(!try ring.wait(50) and ring.next() == null, "    and detached");
    }
    {
        // More records than the buffer has room for at a time, so that it goes round.
        const link = try k.attachProgram("on_tracepoint", .{});
        defer link.close();
        var next: u64 = 0;
        var right = true;
        for (0..100) |_| {
            for (0..50) |i| _ = getpgid(@intCast(1_000_000 + next + i));
            while (ring.next()) |r| {
                const e = std.mem.bytesToValue(Event, r[0..16]);
                right = right and r.len == 16 and e.value == 1_000_000 + next;
                next += 1;
            }
        }
        expect(right and next == 5000, "5000 records through a buffer for 170, in order");
    }
    std.debug.print("{d} failed\n", .{failed});
    if (failed != 0) std.process.exit(1);
}

fn join(path: [:0]const u8) !void {
    const fd: Fd = @intCast(try l.sys(linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0)));
    defer l.close(fd);
    _ = try l.sys(linux.write(fd, "0", 1));
}
