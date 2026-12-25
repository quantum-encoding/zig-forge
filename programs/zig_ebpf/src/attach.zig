//! Attaching programs, and reading what they write into a ring buffer. A link is a file
//! descriptor: when the last copy of it is closed, also by the end of the process, the program
//! is detached. Only a filter made with `Classifier` stays until it is deleted.

const std = @import("std");
const l = @import("linux.zig");
const section = @import("section.zig");
const linux = std.os.linux;
const Fd = l.Fd;
const Error = l.Error;
const Prog = l.Prog;
pub const AttachType = section.AttachType;

pub const Link = struct {
    fd: Fd,
    /// The event under a tracepoint or kprobe.
    event: Fd = -1,

    fn create(prog: Prog, target: u32, at: AttachType, flags: u32) Error!Link {
        const a: l.attr.LinkCreate = .{
            .prog_fd = @bitCast(prog.fd),
            .target_fd = target,
            .attach_type = @intFromEnum(at),
            .flags = flags,
        };
        return .{ .fd = @intCast(try l.call(.link_create, &a)) };
    }

    pub fn close(k: Link) void {
        l.close(k.fd);
        if (k.event >= 0) l.close(k.event);
    }

    /// Puts another program in the place of this one, with no moment without one. For XDP, tcx
    /// and cgroups.
    pub fn update(k: Link, prog: Prog) Error!void {
        const a: l.attr.LinkUpdate = .{ .link_fd = @bitCast(k.fd), .new_prog_fd = @bitCast(prog.fd) };
        _ = try l.call(.link_update, &a);
    }
};

pub const XdpMode = enum(u32) {
    /// In the driver if it can, else in the network stack.
    any = 0,
    stack = 2,
    driver = 4,
};

/// `interface` is its number. Linux 5.9.
pub fn xdp(prog: Prog, interface: u32, mode: XdpMode) Error!Link {
    return .create(prog, interface, .xdp, @intFromEnum(mode));
}

pub const Direction = enum { ingress, egress };

/// Traffic control, as a link. Linux 6.6; `Classifier` works before.
pub fn tcx(prog: Prog, interface: u32, direction: Direction) Error!Link {
    return .create(prog, interface, if (direction == .ingress) .tcx_ingress else .tcx_egress, 0);
}

/// `group` is an open directory of the cgroup v2 file system. Linux 5.7.
pub fn cgroup(prog: Prog, group: Fd, at: AttachType) Error!Link {
    return .create(prog, @bitCast(group), at, 0);
}

/// The name of a tracepoint alone, such as "sys_enter".
pub fn rawTracepoint(prog: Prog, name: []const u8) Error!Link {
    var buf: [128]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch return error.NotFound;
    const a: l.attr.RawTracepoint = .{ .name = @intFromPtr(z.ptr), .prog_fd = @bitCast(prog.fd) };
    return .{ .fd = @intCast(try l.call(.raw_tracepoint_open, &a)) };
}

/// The first 72 bytes of `struct perf_event_attr`, which is all that was there in Linux 2.6.33.
pub const PerfAttr = extern struct {
    type: u32 = 0,
    size: u32 = @sizeOf(PerfAttr),
    config: u64 = 0,
    sample_period: u64 = 0,
    sample_type: u64 = 0,
    read_format: u64 = 0,
    flags: u64 = 0,
    wakeup_events: u32 = 0,
    bp_type: u32 = 0,
    config1: u64 = 0,
    config2: u64 = 0,
};

fn perf(prog: Prog, a: *const PerfAttr) Error!Link {
    const cloexec = 8;
    const everyone: usize = @bitCast(@as(isize, -1));
    const event: Fd = @intCast(try l.sys(linux.syscall5(.perf_event_open, @intFromPtr(a), everyone, 0, everyone, cloexec)));
    errdefer l.close(event);
    var k = try Link.create(prog, @bitCast(event), .perf_event, 0);
    k.event = event;
    errdefer l.close(k.fd);
    const enable = 0x2400;
    _ = try l.sys(linux.ioctl(event, enable, 0));
    return k;
}

fn number(path: [:0]const u8) Error!u32 {
    const fd: Fd = @intCast(try l.sys(linux.open(path, .{ .CLOEXEC = true }, 0)));
    defer l.close(fd);
    var buf: [32]u8 = undefined;
    const n = try l.sys(linux.read(fd, &buf, buf.len));
    return std.fmt.parseInt(u32, std.mem.trim(u8, buf[0..n], " \n"), 10) catch error.Unexpected;
}

/// Names of tracepoints and functions go into paths and to the kernel.
fn isName(name: []const u8) bool {
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.') return false;
    return name.len != 0 and name[0] != '.';
}

/// Such as "syscalls" and "sys_enter_openat". Linux 5.15, for the link; tracefs has to be
/// mounted.
pub fn tracepoint(prog: Prog, category: []const u8, name: []const u8) Error!Link {
    if (!isName(category) or !isName(name)) return error.NotFound;
    var buf: [256]u8 = undefined;
    const id = for ([_][]const u8{ "/sys/kernel/tracing", "/sys/kernel/debug/tracing" }) |root| {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/events/{s}/{s}/id", .{ root, category, name }, 0) catch return error.NotFound;
        break number(path) catch |e| if (e == error.NotFound) continue else return e;
    } else return error.NotFound;
    return perf(prog, &.{ .type = 2, .config = id, .sample_period = 1 });
}

pub const Kprobe = struct {
    /// Bytes from the start of the function.
    offset: u64 = 0,
    /// When the function returns, instead.
    ret: bool = false,
};

/// A function of the kernel. Linux 5.15, for the link.
pub fn kprobe(prog: Prog, function: []const u8, o: Kprobe) Error!Link {
    if (!isName(function)) return error.NotFound;
    var buf: [256]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{function}, 0) catch return error.NotFound;
    const devices = "/sys/bus/event_source/devices/kprobe";
    const kind = try number(devices ++ "/type");
    // "config:0", the bit that means a return probe.
    const bit: u6 = if (o.ret) try retBit(devices ++ "/format/retprobe") else 0;
    return perf(prog, &.{
        .type = kind,
        .config = if (o.ret) @as(u64, 1) << bit else 0,
        .config1 = @intFromPtr(z.ptr),
        .config2 = o.offset,
    });
}

fn retBit(path: [:0]const u8) Error!u6 {
    const fd: Fd = @intCast(try l.sys(linux.open(path, .{ .CLOEXEC = true }, 0)));
    defer l.close(fd);
    var buf: [32]u8 = undefined;
    const text = std.mem.trim(u8, buf[0..try l.sys(linux.read(fd, &buf, buf.len))], " \n");
    if (!std.mem.startsWith(u8, text, "config:")) return error.Unexpected;
    return std.fmt.parseInt(u6, text["config:".len..], 10) catch error.Unexpected;
}

/// A filter of traffic control, through netlink: for kernels before 6.6. It stays when the
/// process ends, and so does the queueing discipline "clsact" that it needs.
pub const Classifier = struct {
    interface: u32,
    direction: Direction,
    /// Filters with lower numbers come first.
    priority: u16 = 1,
    handle: u32 = 1,

    const clsact = 0xffff_fff1;

    pub fn add(c: Classifier, prog: Prog) Error!void {
        const create = 0x400;
        const exclusive = 0x200;
        var q: Message = .init(36, create | exclusive, c.interface, 0xffff_0000, clsact, 0);
        q.attribute(1, "clsact\x00");
        q.send() catch |e| if (e != error.Exists) return e;
        var m = c.message(44, create | exclusive);
        const options = m.open(2);
        m.attribute(6, std.mem.asBytes(&prog.fd));
        m.attribute(7, "zig_ebpf\x00");
        // The program's result is the verdict.
        m.attribute(8, &.{ 1, 0, 0, 0 });
        m.done(options);
        try m.send();
    }

    pub fn delete(c: Classifier) Error!void {
        var m = c.message(45, 0);
        try m.send();
    }

    fn message(c: Classifier, kind: u16, flags: u16) Message {
        const parent: u32 = if (c.direction == .ingress) 0xffff_fff2 else 0xffff_fff3;
        // For every protocol: ETH_P_ALL in network order.
        var m: Message = .init(kind, flags, c.interface, c.handle, parent, @as(u32, c.priority) << 16 | 0x0300);
        m.attribute(1, "bpf\x00");
        return m;
    }
};

/// One request of rtnetlink about traffic control. All are short.
const Message = struct {
    buf: [256]u8 align(4) = @splat(0),
    len: usize = 36,

    fn init(kind: u16, flags: u16, interface: u32, handle: u32, parent: u32, info: u32) Message {
        const request = 1;
        const acknowledge = 4;
        var m: Message = .{};
        std.mem.writeInt(u16, m.buf[4..6], kind, .little);
        std.mem.writeInt(u16, m.buf[6..8], flags | request | acknowledge, .little);
        std.mem.writeInt(u32, m.buf[20..24], interface, .little);
        std.mem.writeInt(u32, m.buf[24..28], handle, .little);
        std.mem.writeInt(u32, m.buf[28..32], parent, .little);
        std.mem.writeInt(u32, m.buf[32..36], info, .little);
        return m;
    }

    fn open(m: *Message, kind: u16) usize {
        std.mem.writeInt(u16, m.buf[m.len + 2 ..][0..2], kind, .little);
        m.len += 4;
        return m.len - 4;
    }

    fn done(m: *Message, at: usize) void {
        std.mem.writeInt(u16, m.buf[at..][0..2], @intCast(m.len - at), .little);
        m.len = std.mem.alignForward(usize, m.len, 4);
    }

    fn attribute(m: *Message, kind: u16, value: []const u8) void {
        const at = m.open(kind);
        @memcpy(m.buf[m.len..][0..value.len], value);
        m.len += value.len;
        m.done(at);
    }

    fn send(m: *Message) Error!void {
        const route = 0;
        const fd: Fd = @intCast(try l.sys(linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, route)));
        defer l.close(fd);
        std.mem.writeInt(u32, m.buf[0..4], @intCast(m.len), .little);
        const to: linux.sockaddr.nl = .{ .pid = 0, .groups = 0 };
        _ = try l.sys(linux.sendto(fd, &m.buf, m.len, 0, @ptrCast(&to), @sizeOf(linux.sockaddr.nl)));
        var answer: [1024]u8 align(4) = undefined;
        const n = try l.sys(linux.recvfrom(fd, &answer, answer.len, 0, null, null));
        const err = 2;
        if (n < 20 or std.mem.readInt(u16, answer[4..6], .little) != err) return error.Unexpected;
        const code = std.mem.readInt(i32, answer[16..20], .little);
        if (code != 0) return l.errorOf(@enumFromInt(@as(u16, @truncate(@abs(code)))));
    }
};

/// The reader of a map of type `ringbuf`. One reader at a time.
pub const RingBuffer = struct {
    fd: Fd,
    /// The consumer's page, then the producer's, then the data twice.
    consumer: []align(std.heap.page_size_min) u8,
    producer: []align(std.heap.page_size_min) const u8,
    size: usize,
    /// The end of the record that `next` returned last.
    at: usize,

    pub fn init(map: l.Map) Error!RingBuffer {
        const page = std.heap.pageSize();
        if (map.type != .ringbuf or map.max_entries == 0) return error.Invalid;
        const c = try mapped(map.fd, page, .{ .READ = true, .WRITE = true }, 0);
        errdefer _ = linux.munmap(c.ptr, c.len);
        const p = try mapped(map.fd, page + 2 * @as(usize, map.max_entries), .{ .READ = true }, page);
        const at = @atomicLoad(usize, @as(*const usize, @ptrCast(c.ptr)), .monotonic);
        return .{ .fd = map.fd, .consumer = c, .producer = p, .size = map.max_entries, .at = at };
    }

    fn mapped(fd: Fd, len: usize, prot: linux.PROT, offset: usize) Error![]align(std.heap.page_size_min) u8 {
        const at = try l.sys(linux.mmap(null, len, prot, .{ .TYPE = .SHARED }, fd, @intCast(offset)));
        return @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(at))[0..len];
    }

    pub fn deinit(r: *RingBuffer) void {
        _ = linux.munmap(r.consumer.ptr, r.consumer.len);
        _ = linux.munmap(r.producer.ptr, r.producer.len);
        r.* = undefined;
    }

    /// The next record, or null when there is none yet. It is valid until the next call, which
    /// gives its room back to the kernel.
    pub fn next(r: *RingBuffer) ?[]const u8 {
        const busy = 1 << 31;
        const discarded = 1 << 30;
        const header = 8;
        const data = r.producer[std.heap.pageSize()..];
        while (true) {
            @atomicStore(usize, @as(*usize, @ptrCast(r.consumer.ptr)), r.at, .release);
            const end = @atomicLoad(usize, @as(*const usize, @ptrCast(r.producer.ptr)), .acquire);
            if (r.at == end) return null;
            const place = r.at & (r.size - 1);
            const word = @atomicLoad(u32, @as(*const u32, @ptrCast(@alignCast(data[place..].ptr))), .acquire);
            // The producer is not done with it, and later ones have to wait for their turn.
            if (word & busy != 0) return null;
            const len: usize = word & (discarded - 1);
            r.at +%= std.mem.alignForward(usize, len + header, 8);
            if (word & discarded == 0) return data[place + header ..][0..len];
        }
    }

    /// Waits until there may be a record. False when the time is over; negative for no limit.
    pub fn wait(r: *const RingBuffer, milliseconds: i32) Error!bool {
        var p = [1]linux.pollfd{.{ .fd = r.fd, .events = linux.POLL.IN, .revents = 0 }};
        const n = linux.poll(&p, 1, milliseconds);
        if (linux.errno(n) == .INTR) return false;
        return try l.sys(n) != 0;
    }
};
