//! The Linux end of `zfw run`: two TAP devices with the filter between them, and a control
//! socket. System calls only, no libc. This is a demonstration and a test bed, not a way to
//! protect a Linux host; it never touches the kernel's own firewall.

const std = @import("std");
const linux = std.os.linux;
const zfw = @import("root.zig");
const describe = @import("describe.zig");
const pcap = @import("pcap.zig");

const max_request = zfw.lang.max_source + 64;
const max_answer = 4 << 20;
/// A client that stalls loses its turn after this long.
const client_patience = 5 * std.time.ns_per_s;

var stopping: bool = false;

fn onSignal(_: linux.SIG) callconv(.c) void {
    @atomicStore(bool, &stopping, true, .monotonic);
}

fn check(rc: usize) error{ PermissionDenied, NoSuchDevice, AddressInUse, ConnectionRefused, NotFound, SystemError }!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .PERM, .ACCES => error.PermissionDenied,
        .NODEV, .NXIO => error.NoSuchDevice,
        .ADDRINUSE => error.AddressInUse,
        .CONNREFUSED => error.ConnectionRefused,
        .NOENT => error.NotFound,
        else => error.SystemError,
    };
}

fn clock() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn tap(name: []const u8) !linux.fd_t {
    const TUNSETIFF = 0x400454CA;
    const IFF_TAP_NO_PI: u16 = 0x0002 | 0x1000;
    if (name.len == 0 or name.len > zfw.types.max_iface) return error.NoSuchDevice;
    const fd: linux.fd_t = @intCast(try check(linux.open("/dev/net/tun", .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0)));
    errdefer _ = linux.close(fd);
    var request: [40]u8 align(8) = @splat(0); // struct ifreq
    @memcpy(request[0..name.len], name);
    std.mem.writeInt(u16, request[16..18], IFF_TAP_NO_PI, .native);
    _ = try check(linux.ioctl(fd, TUNSETIFF, @intFromPtr(&request)));
    return fd;
}

fn address(path: []const u8) !linux.sockaddr.un {
    var a: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len == 0 or path.len >= a.path.len) return error.NotFound;
    @memcpy(a.path[0..path.len], path);
    return a;
}

/// One request at a time: read to the end, answer, close.
const Client = struct {
    fd: linux.fd_t = -1,
    deadline: u64 = 0,
    request: [max_request]u8 = undefined,
    got: usize = 0,
    answer: [max_answer]u8 = undefined,
    len: usize = 0,
    sent: usize = 0,
    answering: bool = false,

    fn close(c: *Client) void {
        if (c.fd >= 0) _ = linux.close(c.fd);
        c.fd = -1;
    }

    fn progress(c: *Client, fw: *zfw.Firewall) void {
        if (!c.answering) {
            if (c.got == c.request.len) return c.close();
            const rc = linux.read(c.fd, c.request[c.got..].ptr, c.request.len - c.got);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .AGAIN, .INTR => return,
                else => return c.close(),
            }
            c.got += rc;
            if (rc != 0) return;
            var w: std.Io.Writer = .fixed(&c.answer);
            w.writeByte('0') catch unreachable; // the buffer is not empty
            const exit = answerTo(fw, c.request[0..c.got], &w) catch '0'; // a listing cut short
            c.answer[0] = exit;
            c.len = w.end;
            c.sent = 0;
            c.answering = true;
        }
        const rc = linux.sendto(c.fd, c.answer[c.sent..].ptr, c.len - c.sent, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => c.sent += rc,
            .AGAIN, .INTR => return,
            else => return c.close(),
        }
        if (c.sent == c.len) c.close();
    }
};

var client: Client = .{};

/// Writes the answer and returns the exit status for zfw, as a digit.
fn answerTo(fw: *zfw.Firewall, request: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!u8 {
    const eol = std.mem.indexOfScalar(u8, request, '\n') orelse request.len;
    var words = std.mem.tokenizeScalar(u8, request[0..eol], ' ');
    const verb = words.next() orelse "";
    const now = clock();
    if (std.mem.eql(u8, verb, "load")) {
        const mode = std.meta.stringToEnum(zfw.Existing, words.next() orelse "") orelse return bad(w);
        const source = request[@min(eol + 1, request.len)..];
        var report: zfw.Report = .{};
        fw.load(source, &report, mode, now) catch {
            try describe.writeProblem("rules", source, &report, w);
            try w.writeAll("nothing changed: the rules in force stay in force\n");
            return '1';
        };
        try describe.writeWarnings("rules", fw.rules(), &report, w);
        try w.print("rule set {d} in force: {d} rules\n", .{ fw.generation, fw.rules().n_rules });
        return '0';
    }
    if (std.mem.eql(u8, verb, "list")) {
        const what = words.next() orelse "";
        if (std.mem.eql(u8, what, "rules")) {
            try describe.writeRules(fw, w);
        } else if (std.mem.eql(u8, what, "status")) {
            try describe.writeStatus(fw, w);
        } else if (std.mem.eql(u8, what, "connections")) {
            for (fw.connections.entries) |*e| if (e.used and e.expires > now) {
                try describe.writeConnection(e, now, w);
                try w.writeByte('\n');
            };
        } else return bad(w);
        return '0';
    }
    if (std.mem.eql(u8, verb, "explain")) {
        const direction = std.meta.stringToEnum(zfw.Direction, words.next() orelse "") orelse return bad(w);
        const iface = zfw.Iface.init(words.next() orelse "") orelse return bad(w);
        const summed = std.mem.eql(u8, words.next() orelse "", "summed");
        const hex = words.next() orelse "";
        var buf: [65536]u8 = undefined;
        const data = std.fmt.hexToBytes(&buf, hex) catch return bad(w);
        const meta: zfw.Meta = .{ .direction = direction, .iface = iface, .now = now, .verify_checksum = summed };
        var trace: zfw.Trace = undefined;
        const d = fw.explain(data, meta, &trace);
        try describe.writeExplanation(fw.rules(), d, &trace, meta, w);
        return if (d.accepted()) '0' else '1';
    }
    return bad(w);
}

fn bad(w: *std.Io.Writer) std.Io.Writer.Error!u8 {
    try w.writeAll("zfw: the filter does not understand this request\n");
    return '2';
}

/// Up to 64 frames from one device to the other.
fn shuttle(fw: *zfw.Firewall, from: linux.fd_t, to: linux.fd_t, direction: zfw.Direction, iface: zfw.Iface) void {
    var frame: [65536]u8 = undefined;
    for (0..64) |_| {
        const rc = linux.read(from, &frame, frame.len);
        if (linux.errno(rc) != .SUCCESS or rc < 14) return;
        const data = frame[0..rc];
        // Address resolution is how Ethernet works at all; everything else must be IP.
        const arp = std.mem.readInt(u16, data[12..14], .big) == 0x0806;
        if (!arp) {
            const ip = pcap.ipOf(data) orelse continue;
            if (!fw.filter(ip, .{ .direction = direction, .iface = iface, .now = clock() }).accepted()) continue;
        }
        _ = linux.write(to, data.ptr, data.len); // a full queue drops, as a wire would
    }
}

pub fn run(outside: []const u8, inside: []const u8, path: []const u8, source: []const u8, mem: anytype, report: *zfw.Report) !void {
    var key: [16]u8 = undefined;
    if (linux.getrandom(&key, key.len, 0) != key.len) return error.SystemError;
    var fw = zfw.Firewall.init(mem.storage(), .{ .hash_key = key });
    try fw.load(source, report, .flush, clock());

    const iface = zfw.Iface.init(outside) orelse return error.NoSuchDevice;
    const out_fd = try tap(outside);
    defer _ = linux.close(out_fd);
    const in_fd = try tap(inside);
    defer _ = linux.close(in_fd);

    const listener: linux.fd_t = @intCast(try check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0)));
    defer _ = linux.close(listener);
    const a = try address(path);
    // Whoever can connect can change the rules: the socket is born private to this user.
    const old = linux.syscall1(.umask, 0o177);
    const bound = check(linux.bind(listener, @ptrCast(&a), @sizeOf(linux.sockaddr.un)));
    _ = linux.syscall1(.umask, old);
    _ = try bound;
    defer _ = linux.unlink(@ptrCast(&a.path));
    _ = try check(linux.listen(listener, 8));

    const action: linux.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.mem.zeroes(linux.sigset_t), .flags = 0 };
    _ = linux.sigaction(.TERM, &action, null);
    _ = linux.sigaction(.INT, &action, null);

    while (!@atomicLoad(bool, &stopping, .monotonic)) {
        const busy = client.fd >= 0;
        var fds = [_]linux.pollfd{
            .{ .fd = out_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = in_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (busy) client.fd else listener, .events = if (busy and client.answering) linux.POLL.OUT else linux.POLL.IN, .revents = 0 },
        };
        const rc = linux.poll(&fds, fds.len, 1000);
        const now = clock();
        fw.tick(now, 256);
        if (busy and now > client.deadline) client.close();
        if (linux.errno(rc) != .SUCCESS or rc == 0) continue;
        if (fds[0].revents != 0) shuttle(&fw, out_fd, in_fd, .in, iface);
        if (fds[1].revents != 0) shuttle(&fw, in_fd, out_fd, .out, iface);
        if (fds[2].revents == 0) continue;
        if (client.fd < 0) {
            const got = linux.accept4(listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
            if (linux.errno(got) != .SUCCESS) continue;
            client.fd = @intCast(got);
            client.deadline = now + client_patience;
            client.got = 0;
            client.answering = false;
        } else client.progress(&fw);
    }
}

/// Send one request to a running filter and read its answer.
pub fn ask(gpa: std.mem.Allocator, path: []const u8, request: []const u8) ![]const u8 {
    const fd: linux.fd_t = @intCast(try check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    defer _ = linux.close(fd);
    const a = try address(path);
    _ = try check(linux.connect(fd, @ptrCast(&a), @sizeOf(linux.sockaddr.un)));
    var sent: usize = 0;
    while (sent < request.len) sent += try check(linux.sendto(fd, request[sent..].ptr, request.len - sent, linux.MSG.NOSIGNAL, null, 0));
    _ = try check(linux.shutdown(fd, linux.SHUT.WR));
    var answer: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (answer.items.len <= max_answer) {
        const n = try check(linux.read(fd, &buf, buf.len));
        if (n == 0) break;
        try answer.appendSlice(gpa, buf[0..n]);
    }
    return answer.items;
}
