//! What the name of a program's section says: its type, and where it goes. The names are those
//! of libbpf.

const std = @import("std");

/// As in the kernel's `enum bpf_attach_type`.
pub const AttachType = enum(u32) {
    cgroup_inet_ingress = 0,
    cgroup_inet_egress = 1,
    cgroup_inet_sock_create = 2,
    cgroup_sock_ops = 3,
    cgroup_device = 6,
    cgroup_inet4_bind = 8,
    cgroup_inet6_bind = 9,
    cgroup_inet4_connect = 10,
    cgroup_inet6_connect = 11,
    cgroup_inet4_post_bind = 12,
    cgroup_inet6_post_bind = 13,
    cgroup_udp4_sendmsg = 14,
    cgroup_udp6_sendmsg = 15,
    cgroup_sysctl = 18,
    cgroup_udp4_recvmsg = 19,
    cgroup_udp6_recvmsg = 20,
    cgroup_getsockopt = 21,
    cgroup_setsockopt = 22,
    cgroup_inet_sock_release = 34,
    xdp = 37,
    perf_event = 41,
    tcx_ingress = 46,
    tcx_egress = 47,
};

/// As in the kernel's `enum bpf_prog_type`.
pub const ProgType = enum(u32) {
    socket_filter = 1,
    kprobe = 2,
    sched_cls = 3,
    tracepoint = 5,
    xdp = 6,
    cgroup_skb = 8,
    cgroup_sock = 9,
    sock_ops = 13,
    cgroup_device = 15,
    raw_tracepoint = 17,
    cgroup_sock_addr = 18,
    cgroup_sysctl = 23,
    cgroup_sockopt = 25,
};

pub const Section = struct {
    type: ProgType,
    /// What the kernel wants to know when it loads the program; null for nothing.
    attach: ?AttachType = null,
    /// What follows the first slash of a tracepoint or kprobe: "syscalls/sys_enter_openat".
    target: []const u8 = "",
    /// A kprobe at the return.
    ret: bool = false,
};

const Entry = struct { []const u8, ProgType, ?AttachType };
const fixed = [_]Entry{
    .{ "socket", .socket_filter, null },
    .{ "xdp", .xdp, .xdp },
    .{ "tc", .sched_cls, null },
    .{ "classifier", .sched_cls, null },
    .{ "tcx/ingress", .sched_cls, .tcx_ingress },
    .{ "tcx/egress", .sched_cls, .tcx_egress },
    .{ "cgroup_skb/ingress", .cgroup_skb, .cgroup_inet_ingress },
    .{ "cgroup_skb/egress", .cgroup_skb, .cgroup_inet_egress },
    .{ "cgroup/sock_create", .cgroup_sock, .cgroup_inet_sock_create },
    .{ "cgroup/sock_release", .cgroup_sock, .cgroup_inet_sock_release },
    .{ "cgroup/post_bind4", .cgroup_sock, .cgroup_inet4_post_bind },
    .{ "cgroup/post_bind6", .cgroup_sock, .cgroup_inet6_post_bind },
    .{ "cgroup/bind4", .cgroup_sock_addr, .cgroup_inet4_bind },
    .{ "cgroup/bind6", .cgroup_sock_addr, .cgroup_inet6_bind },
    .{ "cgroup/connect4", .cgroup_sock_addr, .cgroup_inet4_connect },
    .{ "cgroup/connect6", .cgroup_sock_addr, .cgroup_inet6_connect },
    .{ "cgroup/sendmsg4", .cgroup_sock_addr, .cgroup_udp4_sendmsg },
    .{ "cgroup/sendmsg6", .cgroup_sock_addr, .cgroup_udp6_sendmsg },
    .{ "cgroup/recvmsg4", .cgroup_sock_addr, .cgroup_udp4_recvmsg },
    .{ "cgroup/recvmsg6", .cgroup_sock_addr, .cgroup_udp6_recvmsg },
    .{ "cgroup/sysctl", .cgroup_sysctl, .cgroup_sysctl },
    .{ "cgroup/getsockopt", .cgroup_sockopt, .cgroup_getsockopt },
    .{ "cgroup/setsockopt", .cgroup_sockopt, .cgroup_setsockopt },
    .{ "cgroup/dev", .cgroup_device, .cgroup_device },
    .{ "sockops", .sock_ops, .cgroup_sock_ops },
};

/// Null for a section that this library cannot attach. A "?" in front, which tells libbpf not
/// to load the program by itself, changes nothing here.
pub fn parse(name: []const u8) ?Section {
    const n = if (std.mem.startsWith(u8, name, "?")) name[1..] else name;
    for (fixed) |e| if (std.mem.eql(u8, n, e[0])) return .{ .type = e[1], .attach = e[2] };
    const slash = std.mem.indexOfScalar(u8, n, '/') orelse return null;
    const target = n[slash + 1 ..];
    if (target.len == 0) return null;
    const before = n[0..slash];
    const eql = std.mem.eql;
    if (eql(u8, before, "tracepoint") or eql(u8, before, "tp")) return .{ .type = .tracepoint, .target = target };
    if (eql(u8, before, "raw_tracepoint") or eql(u8, before, "raw_tp")) return .{ .type = .raw_tracepoint, .target = target };
    if (eql(u8, before, "kprobe")) return .{ .type = .kprobe, .target = target };
    if (eql(u8, before, "kretprobe")) return .{ .type = .kprobe, .target = target, .ret = true };
    return null;
}

/// Every name in `fixed`, for the test that compares them with libbpf.
pub fn names() [fixed.len][]const u8 {
    var out: [fixed.len][]const u8 = undefined;
    for (&out, fixed) |*o, e| o.* = e[0];
    return out;
}
