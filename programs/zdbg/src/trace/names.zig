//! The names of Linux's numbers: flags, signals and errors. The values are the kernel's, from
//! its include/uapi headers.

const std = @import("std");
const Arch = @import("../machine.zig").Arch;

pub const Name = struct { u64, []const u8 };

/// How the bits of an argument are written.
pub const Set = struct {
    /// A value among these bits comes first, such as O_RDWR in the flags of open.
    mask: u64 = 0,
    values: []const Name = &.{},
    flags: []const Name = &.{},
    /// What zero is called, if it has a name.
    zero: []const u8 = "0",

    pub fn write(s: Set, w: *std.Io.Writer, v: u64) std.Io.Writer.Error!void {
        if (v == 0 and s.mask == 0) return w.writeAll(s.zero);
        var rest = v;
        var first = true;
        if (s.mask != 0) {
            const x = v & s.mask;
            rest &= ~s.mask;
            for (s.values) |n| {
                if (n[0] == x) {
                    try w.writeAll(n[1]);
                    break;
                }
            } else try w.print("{f}", .{hex(x)});
            first = false;
        }
        for (s.flags) |n| if (n[0] != 0 and rest & n[0] == n[0]) {
            if (!first) try w.writeByte('|');
            try w.writeAll(n[1]);
            rest &= ~n[0];
            first = false;
        };
        if (rest != 0) {
            if (!first) try w.writeByte('|');
            try w.print("0x{x}", .{rest});
        }
    }
};

const Hex = struct {
    v: u64,
    pub fn format(h: Hex, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (h.v == 0) try w.writeByte('0') else try w.print("0x{x}", .{h.v});
    }
};

pub fn hex(v: u64) Hex {
    return .{ .v = v };
}

/// One name out of a list, or the number.
pub fn one(w: *std.Io.Writer, list: []const Name, v: u64) std.Io.Writer.Error!void {
    for (list) |n| if (n[0] == v) return w.writeAll(n[1]);
    try w.print("{f}", .{hex(v)});
}

const open_values = [_]Name{ .{ 0, "O_RDONLY" }, .{ 1, "O_WRONLY" }, .{ 2, "O_RDWR" }, .{ 3, "O_ACCMODE" } };

pub fn open(a: Arch) Set {
    // AArch64 has the numbers of 32-bit ARM for these four.
    return .{ .mask = 3, .values = &open_values, .flags = if (a == .aarch64) &.{
        .{ 0o100, "O_CREAT" },          .{ 0o200, "O_EXCL" },         .{ 0o400, "O_NOCTTY" },       .{ 0o1000, "O_TRUNC" },
        .{ 0o2000, "O_APPEND" },        .{ 0o4000, "O_NONBLOCK" },    .{ 0o4010000, "O_SYNC" },     .{ 0o10000, "O_DSYNC" },
        .{ 0o200000, "O_DIRECT" },      .{ 0o400000, "O_LARGEFILE" }, .{ 0o100000, "O_NOFOLLOW" },  .{ 0o1000000, "O_NOATIME" },
        .{ 0o2000000, "O_CLOEXEC" },    .{ 0o10000000, "O_PATH" },    .{ 0o20040000, "O_TMPFILE" }, .{ 0o40000, "O_DIRECTORY" },
        .{ 0o20000000, "__O_TMPFILE" },
    } else &.{
        .{ 0o100, "O_CREAT" },          .{ 0o200, "O_EXCL" },         .{ 0o400, "O_NOCTTY" },       .{ 0o1000, "O_TRUNC" },
        .{ 0o2000, "O_APPEND" },        .{ 0o4000, "O_NONBLOCK" },    .{ 0o4010000, "O_SYNC" },     .{ 0o10000, "O_DSYNC" },
        .{ 0o40000, "O_DIRECT" },       .{ 0o100000, "O_LARGEFILE" }, .{ 0o400000, "O_NOFOLLOW" },  .{ 0o1000000, "O_NOATIME" },
        .{ 0o2000000, "O_CLOEXEC" },    .{ 0o10000000, "O_PATH" },    .{ 0o20200000, "O_TMPFILE" }, .{ 0o200000, "O_DIRECTORY" },
        .{ 0o20000000, "__O_TMPFILE" },
    } };
}

pub const prot: Set = .{ .zero = "PROT_NONE", .flags = &.{ .{ 1, "PROT_READ" }, .{ 2, "PROT_WRITE" }, .{ 4, "PROT_EXEC" }, .{ 8, "PROT_SEM" }, .{ 0x01000000, "PROT_GROWSDOWN" }, .{ 0x02000000, "PROT_GROWSUP" } } };
pub const map: Set = .{ .mask = 0xf, .values = &.{ .{ 0, "MAP_FILE" }, .{ 1, "MAP_SHARED" }, .{ 2, "MAP_PRIVATE" }, .{ 3, "MAP_SHARED_VALIDATE" } }, .flags = &.{
    .{ 0x40, "MAP_32BIT" },        .{ 0x10, "MAP_FIXED" },               .{ 0x20, "MAP_ANONYMOUS" },  .{ 0x4000, "MAP_NORESERVE" },
    .{ 0x8000, "MAP_POPULATE" },   .{ 0x10000, "MAP_NONBLOCK" },         .{ 0x100, "MAP_GROWSDOWN" }, .{ 0x800, "MAP_DENYWRITE" },
    .{ 0x1000, "MAP_EXECUTABLE" }, .{ 0x2000, "MAP_LOCKED" },            .{ 0x20000, "MAP_STACK" },   .{ 0x40000, "MAP_HUGETLB" },
    .{ 0x80000, "MAP_SYNC" },      .{ 0x100000, "MAP_FIXED_NOREPLACE" },
} };
pub const mremap: Set = .{ .flags = &.{ .{ 1, "MREMAP_MAYMOVE" }, .{ 2, "MREMAP_FIXED" }, .{ 4, "MREMAP_DONTUNMAP" } } };
pub const msync: Set = .{ .flags = &.{ .{ 1, "MS_ASYNC" }, .{ 2, "MS_INVALIDATE" }, .{ 4, "MS_SYNC" } } };
pub const access: Set = .{ .zero = "F_OK", .flags = &.{ .{ 4, "R_OK" }, .{ 2, "W_OK" }, .{ 1, "X_OK" } } };
pub const at: Set = .{ .flags = &.{
    .{ 0x100, "AT_SYMLINK_NOFOLLOW" }, .{ 0x200, "AT_REMOVEDIR" },         .{ 0x400, "AT_SYMLINK_FOLLOW" },   .{ 0x800, "AT_NO_AUTOMOUNT" },
    .{ 0x1000, "AT_EMPTY_PATH" },      .{ 0x2000, "AT_STATX_FORCE_SYNC" }, .{ 0x4000, "AT_STATX_DONT_SYNC" }, .{ 0x8000, "AT_RECURSIVE" },
} };
pub const at_access: Set = .{ .flags = &.{ .{ 0x100, "AT_SYMLINK_NOFOLLOW" }, .{ 0x200, "AT_EACCESS" }, .{ 0x1000, "AT_EMPTY_PATH" } } };
/// The way to synchronize comes first and has a name when it is zero.
pub const statx: Set = .{ .mask = 0x6000, .values = &.{ .{ 0, "AT_STATX_SYNC_AS_STAT" }, .{ 0x2000, "AT_STATX_FORCE_SYNC" }, .{ 0x4000, "AT_STATX_DONT_SYNC" } }, .flags = at.flags };
pub const statx_mask: Set = .{ .flags = &.{
    .{ 0xfff, "STATX_ALL" },    .{ 0x7ff, "STATX_BASIC_STATS" }, .{ 0x1, "STATX_TYPE" },      .{ 0x2, "STATX_MODE" },
    .{ 0x4, "STATX_NLINK" },    .{ 0x8, "STATX_UID" },           .{ 0x10, "STATX_GID" },      .{ 0x20, "STATX_ATIME" },
    .{ 0x40, "STATX_MTIME" },   .{ 0x80, "STATX_CTIME" },        .{ 0x100, "STATX_INO" },     .{ 0x200, "STATX_SIZE" },
    .{ 0x400, "STATX_BLOCKS" }, .{ 0x800, "STATX_BTIME" },       .{ 0x1000, "STATX_MNT_ID" }, .{ 0x2000, "STATX_DIOALIGN" },
} };
pub const clone: []const Name = &.{
    .{ 0x100, "CLONE_VM" },                  .{ 0x200, "CLONE_FS" },                .{ 0x400, "CLONE_FILES" },       .{ 0x800, "CLONE_SIGHAND" },
    .{ 0x1000, "CLONE_PIDFD" },              .{ 0x2000, "CLONE_PTRACE" },           .{ 0x4000, "CLONE_VFORK" },      .{ 0x8000, "CLONE_PARENT" },
    .{ 0x10000, "CLONE_THREAD" },            .{ 0x20000, "CLONE_NEWNS" },           .{ 0x40000, "CLONE_SYSVSEM" },   .{ 0x80000, "CLONE_SETTLS" },
    .{ 0x100000, "CLONE_PARENT_SETTID" },    .{ 0x200000, "CLONE_CHILD_CLEARTID" }, .{ 0x400000, "CLONE_DETACHED" }, .{ 0x800000, "CLONE_UNTRACED" },
    .{ 0x1000000, "CLONE_CHILD_SETTID" },    .{ 0x2000000, "CLONE_NEWCGROUP" },     .{ 0x4000000, "CLONE_NEWUTS" },  .{ 0x8000000, "CLONE_NEWIPC" },
    .{ 0x10000000, "CLONE_NEWUSER" },        .{ 0x20000000, "CLONE_NEWPID" },       .{ 0x40000000, "CLONE_NEWNET" }, .{ 0x80000000, "CLONE_IO" },
    .{ 0x100000000, "CLONE_CLEAR_SIGHAND" }, .{ 0x200000000, "CLONE_INTO_CGROUP" },
};
pub const wait: Set = .{ .flags = &.{ .{ 1, "WNOHANG" }, .{ 2, "WSTOPPED" }, .{ 4, "WEXITED" }, .{ 8, "WCONTINUED" }, .{ 0x1000000, "WNOWAIT" }, .{ 0x20000000, "__WNOTHREAD" }, .{ 0x40000000, "__WALL" }, .{ 0x80000000, "__WCLONE" } } };
/// wait4 takes fewer of them.
pub const wait4: Set = .{ .flags = &.{ .{ 1, "WNOHANG" }, .{ 2, "WSTOPPED" }, .{ 8, "WCONTINUED" }, .{ 0x20000000, "__WNOTHREAD" }, .{ 0x40000000, "__WALL" }, .{ 0x80000000, "__WCLONE" } } };
pub const pipe: Set = .{ .flags = &.{ .{ 0o4000, "O_NONBLOCK" }, .{ 0o2000000, "O_CLOEXEC" }, .{ 0o200, "O_NOTIFICATION_PIPE" } } };
pub const random: Set = .{ .flags = &.{ .{ 1, "GRND_NONBLOCK" }, .{ 2, "GRND_RANDOM" }, .{ 4, "GRND_INSECURE" } } };
pub const eventfd: Set = .{ .flags = &.{ .{ 1, "EFD_SEMAPHORE" }, .{ 0o4000, "EFD_NONBLOCK" }, .{ 0o2000000, "EFD_CLOEXEC" } } };
pub const epoll_create: Set = .{ .flags = &.{.{ 0o2000000, "EPOLL_CLOEXEC" }} };
pub const socket_type: Set = .{ .mask = 0xf, .values = &.{ .{ 1, "SOCK_STREAM" }, .{ 2, "SOCK_DGRAM" }, .{ 3, "SOCK_RAW" }, .{ 4, "SOCK_RDM" }, .{ 5, "SOCK_SEQPACKET" }, .{ 6, "SOCK_DCCP" }, .{ 10, "SOCK_PACKET" } }, .flags = &.{ .{ 0o2000000, "SOCK_CLOEXEC" }, .{ 0o4000, "SOCK_NONBLOCK" } } };
pub const accept: Set = .{ .flags = socket_type.flags };
pub const msg: Set = .{ .flags = &.{
    .{ 1, "MSG_OOB" },       .{ 2, "MSG_PEEK" },             .{ 4, "MSG_DONTROUTE" },        .{ 8, "MSG_CTRUNC" },            .{ 0x10, "MSG_PROXY" },
    .{ 0x20, "MSG_TRUNC" },  .{ 0x40, "MSG_DONTWAIT" },      .{ 0x80, "MSG_EOR" },           .{ 0x100, "MSG_WAITALL" },       .{ 0x200, "MSG_FIN" },
    .{ 0x400, "MSG_SYN" },   .{ 0x800, "MSG_CONFIRM" },      .{ 0x1000, "MSG_RST" },         .{ 0x2000, "MSG_ERRQUEUE" },     .{ 0x4000, "MSG_NOSIGNAL" },
    .{ 0x8000, "MSG_MORE" }, .{ 0x10000, "MSG_WAITFORONE" }, .{ 0x4000000, "MSG_ZEROCOPY" }, .{ 0x20000000, "MSG_FASTOPEN" }, .{ 0x40000000, "MSG_CMSG_CLOEXEC" },
} };
pub const poll: Set = .{ .flags = &.{ .{ 1, "POLLIN" }, .{ 2, "POLLPRI" }, .{ 4, "POLLOUT" }, .{ 0x40, "POLLRDNORM" }, .{ 0x80, "POLLRDBAND" }, .{ 0x100, "POLLWRNORM" }, .{ 0x200, "POLLWRBAND" }, .{ 0x400, "POLLMSG" }, .{ 8, "POLLERR" }, .{ 0x10, "POLLHUP" }, .{ 0x20, "POLLNVAL" }, .{ 0x2000, "POLLRDHUP" } } };
pub const epoll: Set = .{ .flags = &.{ .{ 1, "EPOLLIN" }, .{ 2, "EPOLLPRI" }, .{ 4, "EPOLLOUT" }, .{ 0x40, "EPOLLRDNORM" }, .{ 0x80, "EPOLLRDBAND" }, .{ 0x100, "EPOLLWRNORM" }, .{ 0x200, "EPOLLWRBAND" }, .{ 0x400, "EPOLLMSG" }, .{ 8, "EPOLLERR" }, .{ 0x10, "EPOLLHUP" }, .{ 0x2000, "EPOLLRDHUP" }, .{ 1 << 28, "EPOLLEXCLUSIVE" }, .{ 1 << 29, "EPOLLWAKEUP" }, .{ 1 << 30, "EPOLLONESHOT" }, .{ 1 << 31, "EPOLLET" } } };
pub const sa: Set = .{ .flags = &.{ .{ 0x04000000, "SA_RESTORER" }, .{ 0x08000000, "SA_ONSTACK" }, .{ 0x10000000, "SA_RESTART" }, .{ 0x40000000, "SA_NODEFER" }, .{ 0x80000000, "SA_RESETHAND" }, .{ 1, "SA_NOCLDSTOP" }, .{ 2, "SA_NOCLDWAIT" }, .{ 4, "SA_SIGINFO" }, .{ 0x800, "SA_EXPOSE_TAGBITS" } } };
pub const rename: Set = .{ .flags = &.{ .{ 1, "RENAME_NOREPLACE" }, .{ 2, "RENAME_EXCHANGE" }, .{ 4, "RENAME_WHITEOUT" } } };
pub const memfd: Set = .{ .flags = &.{ .{ 1, "MFD_CLOEXEC" }, .{ 2, "MFD_ALLOW_SEALING" }, .{ 4, "MFD_HUGETLB" }, .{ 8, "MFD_NOEXEC_SEAL" }, .{ 0x10, "MFD_EXEC" } } };
pub const fallocate: Set = .{ .flags = &.{ .{ 1, "FALLOC_FL_KEEP_SIZE" }, .{ 2, "FALLOC_FL_PUNCH_HOLE" }, .{ 4, "FALLOC_FL_NO_HIDE_STALE" }, .{ 8, "FALLOC_FL_COLLAPSE_RANGE" }, .{ 0x10, "FALLOC_FL_ZERO_RANGE" }, .{ 0x20, "FALLOC_FL_INSERT_RANGE" }, .{ 0x40, "FALLOC_FL_UNSHARE_RANGE" } } };
pub const splice: Set = .{ .flags = &.{ .{ 1, "SPLICE_F_MOVE" }, .{ 2, "SPLICE_F_NONBLOCK" }, .{ 4, "SPLICE_F_MORE" }, .{ 8, "SPLICE_F_GIFT" } } };
pub const flock: Set = .{ .flags = &.{ .{ 1, "LOCK_SH" }, .{ 2, "LOCK_EX" }, .{ 8, "LOCK_UN" }, .{ 4, "LOCK_NB" } } };
pub const fd_flags: Set = .{ .flags = &.{.{ 1, "FD_CLOEXEC" }} };
pub const close_range: Set = .{ .flags = &.{ .{ 2, "CLOSE_RANGE_UNSHARE" }, .{ 4, "CLOSE_RANGE_CLOEXEC" } } };
pub const rseq: Set = .{ .flags = &.{.{ 1, "RSEQ_FLAG_UNREGISTER" }} };
pub const timer: Set = .{ .flags = &.{.{ 1, "TIMER_ABSTIME" }} };
pub const xattr: Set = .{ .flags = &.{ .{ 1, "XATTR_CREATE" }, .{ 2, "XATTR_REPLACE" } } };
pub const inotify: Set = .{ .flags = &.{ .{ 0o4000, "IN_NONBLOCK" }, .{ 0o2000000, "IN_CLOEXEC" } } };
pub const mlock: Set = .{ .flags = &.{ .{ 1, "MCL_CURRENT" }, .{ 2, "MCL_FUTURE" }, .{ 4, "MCL_ONFAULT" } } };

pub const whence: []const Name = &.{ .{ 0, "SEEK_SET" }, .{ 1, "SEEK_CUR" }, .{ 2, "SEEK_END" }, .{ 3, "SEEK_DATA" }, .{ 4, "SEEK_HOLE" } };
pub const madvise: []const Name = &.{ .{ 0, "MADV_NORMAL" }, .{ 1, "MADV_RANDOM" }, .{ 2, "MADV_SEQUENTIAL" }, .{ 3, "MADV_WILLNEED" }, .{ 4, "MADV_DONTNEED" }, .{ 8, "MADV_FREE" }, .{ 9, "MADV_REMOVE" }, .{ 10, "MADV_DONTFORK" }, .{ 11, "MADV_DOFORK" }, .{ 12, "MADV_MERGEABLE" }, .{ 13, "MADV_UNMERGEABLE" }, .{ 14, "MADV_HUGEPAGE" }, .{ 15, "MADV_NOHUGEPAGE" }, .{ 16, "MADV_DONTDUMP" }, .{ 17, "MADV_DODUMP" }, .{ 18, "MADV_WIPEONFORK" }, .{ 19, "MADV_KEEPONFORK" }, .{ 20, "MADV_COLD" }, .{ 21, "MADV_PAGEOUT" }, .{ 22, "MADV_POPULATE_READ" }, .{ 23, "MADV_POPULATE_WRITE" }, .{ 25, "MADV_COLLAPSE" } };
pub const fadvise: []const Name = &.{ .{ 0, "POSIX_FADV_NORMAL" }, .{ 1, "POSIX_FADV_RANDOM" }, .{ 2, "POSIX_FADV_SEQUENTIAL" }, .{ 3, "POSIX_FADV_WILLNEED" }, .{ 4, "POSIX_FADV_DONTNEED" }, .{ 5, "POSIX_FADV_NOREUSE" } };
pub const rlimit: []const Name = &.{ .{ 0, "RLIMIT_CPU" }, .{ 1, "RLIMIT_FSIZE" }, .{ 2, "RLIMIT_DATA" }, .{ 3, "RLIMIT_STACK" }, .{ 4, "RLIMIT_CORE" }, .{ 5, "RLIMIT_RSS" }, .{ 6, "RLIMIT_NPROC" }, .{ 7, "RLIMIT_NOFILE" }, .{ 8, "RLIMIT_MEMLOCK" }, .{ 9, "RLIMIT_AS" }, .{ 10, "RLIMIT_LOCKS" }, .{ 11, "RLIMIT_SIGPENDING" }, .{ 12, "RLIMIT_MSGQUEUE" }, .{ 13, "RLIMIT_NICE" }, .{ 14, "RLIMIT_RTPRIO" }, .{ 15, "RLIMIT_RTTIME" } };
pub const clock: []const Name = &.{ .{ 0, "CLOCK_REALTIME" }, .{ 1, "CLOCK_MONOTONIC" }, .{ 2, "CLOCK_PROCESS_CPUTIME_ID" }, .{ 3, "CLOCK_THREAD_CPUTIME_ID" }, .{ 4, "CLOCK_MONOTONIC_RAW" }, .{ 5, "CLOCK_REALTIME_COARSE" }, .{ 6, "CLOCK_MONOTONIC_COARSE" }, .{ 7, "CLOCK_BOOTTIME" }, .{ 8, "CLOCK_REALTIME_ALARM" }, .{ 9, "CLOCK_BOOTTIME_ALARM" }, .{ 11, "CLOCK_TAI" } };
pub const sigmask_how: []const Name = &.{ .{ 0, "SIG_BLOCK" }, .{ 1, "SIG_UNBLOCK" }, .{ 2, "SIG_SETMASK" } };
pub const arch_prctl: []const Name = &.{ .{ 0x1001, "ARCH_SET_GS" }, .{ 0x1002, "ARCH_SET_FS" }, .{ 0x1003, "ARCH_GET_FS" }, .{ 0x1004, "ARCH_GET_GS" }, .{ 0x1011, "ARCH_GET_CPUID" }, .{ 0x1012, "ARCH_SET_CPUID" } };
pub const family: []const Name = &.{ .{ 0, "AF_UNSPEC" }, .{ 1, "AF_UNIX" }, .{ 2, "AF_INET" }, .{ 10, "AF_INET6" }, .{ 16, "AF_NETLINK" }, .{ 17, "AF_PACKET" }, .{ 38, "AF_ALG" }, .{ 40, "AF_VSOCK" } };
pub const shutdown: []const Name = &.{ .{ 0, "SHUT_RD" }, .{ 1, "SHUT_WR" }, .{ 2, "SHUT_RDWR" } };
pub const ip: []const Name = &.{ .{ 0, "IPPROTO_IP" }, .{ 1, "IPPROTO_ICMP" }, .{ 6, "IPPROTO_TCP" }, .{ 17, "IPPROTO_UDP" }, .{ 41, "IPPROTO_IPV6" }, .{ 58, "IPPROTO_ICMPV6" }, .{ 255, "IPPROTO_RAW" } };
pub const netlink: []const Name = &.{ .{ 0, "NETLINK_ROUTE" }, .{ 2, "NETLINK_USERSOCK" }, .{ 4, "NETLINK_SOCK_DIAG" }, .{ 7, "NETLINK_SELINUX" }, .{ 9, "NETLINK_AUDIT" }, .{ 12, "NETLINK_NETFILTER" }, .{ 15, "NETLINK_KOBJECT_UEVENT" }, .{ 16, "NETLINK_GENERIC" }, .{ 21, "NETLINK_CRYPTO" } };
pub const level: []const Name = &.{ .{ 0, "SOL_IP" }, .{ 1, "SOL_SOCKET" }, .{ 6, "SOL_TCP" }, .{ 17, "SOL_UDP" }, .{ 41, "SOL_IPV6" }, .{ 270, "SOL_NETLINK" } };
pub const socket_option: []const Name = &.{ .{ 1, "SO_DEBUG" }, .{ 2, "SO_REUSEADDR" }, .{ 3, "SO_TYPE" }, .{ 4, "SO_ERROR" }, .{ 5, "SO_DONTROUTE" }, .{ 6, "SO_BROADCAST" }, .{ 7, "SO_SNDBUF" }, .{ 8, "SO_RCVBUF" }, .{ 9, "SO_KEEPALIVE" }, .{ 10, "SO_OOBINLINE" }, .{ 12, "SO_PRIORITY" }, .{ 13, "SO_LINGER" }, .{ 15, "SO_REUSEPORT" }, .{ 16, "SO_PASSCRED" }, .{ 17, "SO_PEERCRED" }, .{ 20, "SO_RCVTIMEO_OLD" }, .{ 21, "SO_SNDTIMEO_OLD" }, .{ 25, "SO_BINDTODEVICE" }, .{ 26, "SO_ATTACH_FILTER" }, .{ 28, "SO_PEERNAME" }, .{ 30, "SO_ACCEPTCONN" }, .{ 32, "SO_SNDBUFFORCE" }, .{ 33, "SO_RCVBUFFORCE" }, .{ 38, "SO_PROTOCOL" }, .{ 39, "SO_DOMAIN" } };
pub const tcp_option: []const Name = &.{ .{ 1, "TCP_NODELAY" }, .{ 2, "TCP_MAXSEG" }, .{ 3, "TCP_CORK" }, .{ 4, "TCP_KEEPIDLE" }, .{ 5, "TCP_KEEPINTVL" }, .{ 6, "TCP_KEEPCNT" }, .{ 7, "TCP_SYNCNT" }, .{ 9, "TCP_DEFER_ACCEPT" }, .{ 11, "TCP_INFO" }, .{ 12, "TCP_QUICKACK" }, .{ 13, "TCP_CONGESTION" }, .{ 18, "TCP_USER_TIMEOUT" }, .{ 23, "TCP_FASTOPEN" }, .{ 30, "TCP_FASTOPEN_CONNECT" } };
pub const netlink_option: []const Name = &.{ .{ 1, "NETLINK_ADD_MEMBERSHIP" }, .{ 2, "NETLINK_DROP_MEMBERSHIP" }, .{ 3, "NETLINK_PKTINFO" }, .{ 4, "NETLINK_BROADCAST_ERROR" }, .{ 5, "NETLINK_NO_ENOBUFS" }, .{ 8, "NETLINK_LISTEN_ALL_NSID" }, .{ 9, "NETLINK_LIST_MEMBERSHIPS" }, .{ 10, "NETLINK_CAP_ACK" }, .{ 11, "NETLINK_EXT_ACK" }, .{ 12, "NETLINK_GET_STRICT_CHK" } };
/// By number, without the "CAP_".
pub const capabilities = [_][]const u8{ "CHOWN", "DAC_OVERRIDE", "DAC_READ_SEARCH", "FOWNER", "FSETID", "KILL", "SETGID", "SETUID", "SETPCAP", "LINUX_IMMUTABLE", "NET_BIND_SERVICE", "NET_BROADCAST", "NET_ADMIN", "NET_RAW", "IPC_LOCK", "IPC_OWNER", "SYS_MODULE", "SYS_RAWIO", "SYS_CHROOT", "SYS_PTRACE", "SYS_PACCT", "SYS_ADMIN", "SYS_BOOT", "SYS_NICE", "SYS_RESOURCE", "SYS_TIME", "SYS_TTY_CONFIG", "MKNOD", "LEASE", "AUDIT_WRITE", "AUDIT_CONTROL", "SETFCAP", "MAC_OVERRIDE", "MAC_ADMIN", "SYSLOG", "WAKE_ALARM", "BLOCK_SUSPEND", "AUDIT_READ", "PERFMON", "BPF", "CHECKPOINT_RESTORE" };
pub const futex_op: []const Name = &.{ .{ 0, "FUTEX_WAIT" }, .{ 1, "FUTEX_WAKE" }, .{ 2, "FUTEX_FD" }, .{ 3, "FUTEX_REQUEUE" }, .{ 4, "FUTEX_CMP_REQUEUE" }, .{ 5, "FUTEX_WAKE_OP" }, .{ 6, "FUTEX_LOCK_PI" }, .{ 7, "FUTEX_UNLOCK_PI" }, .{ 8, "FUTEX_TRYLOCK_PI" }, .{ 9, "FUTEX_WAIT_BITSET" }, .{ 10, "FUTEX_WAKE_BITSET" }, .{ 11, "FUTEX_WAIT_REQUEUE_PI" }, .{ 12, "FUTEX_CMP_REQUEUE_PI" }, .{ 13, "FUTEX_LOCK_PI2" } };
pub const epoll_op: []const Name = &.{ .{ 1, "EPOLL_CTL_ADD" }, .{ 2, "EPOLL_CTL_DEL" }, .{ 3, "EPOLL_CTL_MOD" } };
pub const fcntl: []const Name = &.{ .{ 0, "F_DUPFD" }, .{ 1, "F_GETFD" }, .{ 2, "F_SETFD" }, .{ 3, "F_GETFL" }, .{ 4, "F_SETFL" }, .{ 5, "F_GETLK" }, .{ 6, "F_SETLK" }, .{ 7, "F_SETLKW" }, .{ 8, "F_SETOWN" }, .{ 9, "F_GETOWN" }, .{ 10, "F_SETSIG" }, .{ 11, "F_GETSIG" }, .{ 15, "F_SETOWN_EX" }, .{ 16, "F_GETOWN_EX" }, .{ 36, "F_OFD_GETLK" }, .{ 37, "F_OFD_SETLK" }, .{ 38, "F_OFD_SETLKW" }, .{ 1024, "F_SETLEASE" }, .{ 1025, "F_GETLEASE" }, .{ 1026, "F_NOTIFY" }, .{ 1030, "F_DUPFD_CLOEXEC" }, .{ 1031, "F_SETPIPE_SZ" }, .{ 1032, "F_GETPIPE_SZ" }, .{ 1033, "F_ADD_SEALS" }, .{ 1034, "F_GET_SEALS" } };
pub const ioctl: []const Name = &.{ .{ 0x5401, "TCGETS" }, .{ 0x5402, "TCSETS" }, .{ 0x5403, "TCSETSW" }, .{ 0x5404, "TCSETSF" }, .{ 0x540e, "TIOCSCTTY" }, .{ 0x540f, "TIOCGPGRP" }, .{ 0x5410, "TIOCSPGRP" }, .{ 0x5413, "TIOCGWINSZ" }, .{ 0x5414, "TIOCSWINSZ" }, .{ 0x541b, "FIONREAD" }, .{ 0x5421, "FIONBIO" }, .{ 0x5450, "FIONCLEX" }, .{ 0x5451, "FIOCLEX" }, .{ 0x5452, "FIOASYNC" }, .{ 0x40049409, "FICLONE" }, .{ 0x80045430, "TIOCGPTN" }, .{ 0x40045431, "TIOCSPTLCK" }, .{ 0x8910, "SIOCGIFNAME" }, .{ 0x8913, "SIOCGIFFLAGS" }, .{ 0x8915, "SIOCGIFADDR" }, .{ 0x8942, "SIOCGIFTXQLEN" } };
pub const prctl: []const Name = &.{ .{ 1, "PR_SET_PDEATHSIG" }, .{ 2, "PR_GET_PDEATHSIG" }, .{ 3, "PR_GET_DUMPABLE" }, .{ 4, "PR_SET_DUMPABLE" }, .{ 7, "PR_GET_KEEPCAPS" }, .{ 8, "PR_SET_KEEPCAPS" }, .{ 15, "PR_SET_NAME" }, .{ 16, "PR_GET_NAME" }, .{ 21, "PR_GET_SECCOMP" }, .{ 22, "PR_SET_SECCOMP" }, .{ 23, "PR_CAPBSET_READ" }, .{ 24, "PR_CAPBSET_DROP" }, .{ 36, "PR_SET_CHILD_SUBREAPER" }, .{ 38, "PR_SET_NO_NEW_PRIVS" }, .{ 39, "PR_GET_NO_NEW_PRIVS" }, .{ 47, "PR_CAP_AMBIENT" }, .{ 0x53564d41, "PR_SET_VMA" }, .{ 0x59616d61, "PR_SET_PTRACER" } };

const signals = [_][]const u8{ "", "HUP", "INT", "QUIT", "ILL", "TRAP", "ABRT", "BUS", "FPE", "KILL", "USR1", "SEGV", "USR2", "PIPE", "ALRM", "TERM", "STKFLT", "CHLD", "CONT", "STOP", "TSTP", "TTIN", "TTOU", "URG", "XCPU", "XFSZ", "VTALRM", "PROF", "WINCH", "IO", "PWR", "SYS" };

/// Without the "SIG".
pub fn signalName(n: u64) ?[]const u8 {
    return if (n > 0 and n < signals.len) signals[@intCast(n)] else null;
}

pub fn signal(w: *std.Io.Writer, n: u64) std.Io.Writer.Error!void {
    if (signalName(n)) |s| return w.print("SIG{s}", .{s});
    if (n == 32) return w.writeAll("SIGRTMIN");
    if (n > 32 and n <= 64) return w.print("SIGRT_{d}", .{n - 32});
    try w.print("{d}", .{n});
}

const Error = struct { u16, []const u8, []const u8 };

pub const errors = [_]Error{
    .{ 1, "EPERM", "Operation not permitted" },                      .{ 2, "ENOENT", "No such file or directory" },
    .{ 3, "ESRCH", "No such process" },                              .{ 4, "EINTR", "Interrupted system call" },
    .{ 5, "EIO", "Input/output error" },                             .{ 6, "ENXIO", "No such device or address" },
    .{ 7, "E2BIG", "Argument list too long" },                       .{ 8, "ENOEXEC", "Exec format error" },
    .{ 9, "EBADF", "Bad file descriptor" },                          .{ 10, "ECHILD", "No child processes" },
    .{ 11, "EAGAIN", "Resource temporarily unavailable" },           .{ 12, "ENOMEM", "Cannot allocate memory" },
    .{ 13, "EACCES", "Permission denied" },                          .{ 14, "EFAULT", "Bad address" },
    .{ 15, "ENOTBLK", "Block device required" },                     .{ 16, "EBUSY", "Device or resource busy" },
    .{ 17, "EEXIST", "File exists" },                                .{ 18, "EXDEV", "Invalid cross-device link" },
    .{ 19, "ENODEV", "No such device" },                             .{ 20, "ENOTDIR", "Not a directory" },
    .{ 21, "EISDIR", "Is a directory" },                             .{ 22, "EINVAL", "Invalid argument" },
    .{ 23, "ENFILE", "Too many open files in system" },              .{ 24, "EMFILE", "Too many open files" },
    .{ 25, "ENOTTY", "Inappropriate ioctl for device" },             .{ 26, "ETXTBSY", "Text file busy" },
    .{ 27, "EFBIG", "File too large" },                              .{ 28, "ENOSPC", "No space left on device" },
    .{ 29, "ESPIPE", "Illegal seek" },                               .{ 30, "EROFS", "Read-only file system" },
    .{ 31, "EMLINK", "Too many links" },                             .{ 32, "EPIPE", "Broken pipe" },
    .{ 33, "EDOM", "Numerical argument out of domain" },             .{ 34, "ERANGE", "Numerical result out of range" },
    .{ 35, "EDEADLK", "Resource deadlock avoided" },                 .{ 36, "ENAMETOOLONG", "File name too long" },
    .{ 37, "ENOLCK", "No locks available" },                         .{ 38, "ENOSYS", "Function not implemented" },
    .{ 39, "ENOTEMPTY", "Directory not empty" },                     .{ 40, "ELOOP", "Too many levels of symbolic links" },
    .{ 61, "ENODATA", "No data available" },                         .{ 62, "ETIME", "Timer expired" },
    .{ 71, "EPROTO", "Protocol error" },                             .{ 74, "EBADMSG", "Bad message" },
    .{ 75, "EOVERFLOW", "Value too large for defined data type" },   .{ 84, "EILSEQ", "Invalid or incomplete multibyte or wide character" },
    .{ 88, "ENOTSOCK", "Socket operation on non-socket" },           .{ 89, "EDESTADDRREQ", "Destination address required" },
    .{ 90, "EMSGSIZE", "Message too long" },                         .{ 91, "EPROTOTYPE", "Protocol wrong type for socket" },
    .{ 92, "ENOPROTOOPT", "Protocol not available" },                .{ 93, "EPROTONOSUPPORT", "Protocol not supported" },
    .{ 94, "ESOCKTNOSUPPORT", "Socket type not supported" },         .{ 95, "EOPNOTSUPP", "Operation not supported" },
    .{ 96, "EPFNOSUPPORT", "Protocol family not supported" },        .{ 97, "EAFNOSUPPORT", "Address family not supported by protocol" },
    .{ 98, "EADDRINUSE", "Address already in use" },                 .{ 99, "EADDRNOTAVAIL", "Cannot assign requested address" },
    .{ 100, "ENETDOWN", "Network is down" },                         .{ 101, "ENETUNREACH", "Network is unreachable" },
    .{ 103, "ECONNABORTED", "Software caused connection abort" },    .{ 104, "ECONNRESET", "Connection reset by peer" },
    .{ 105, "ENOBUFS", "No buffer space available" },                .{ 106, "EISCONN", "Transport endpoint is already connected" },
    .{ 107, "ENOTCONN", "Transport endpoint is not connected" },     .{ 110, "ETIMEDOUT", "Connection timed out" },
    .{ 111, "ECONNREFUSED", "Connection refused" },                  .{ 113, "EHOSTUNREACH", "No route to host" },
    .{ 114, "EALREADY", "Operation already in progress" },           .{ 115, "EINPROGRESS", "Operation now in progress" },
    .{ 116, "ESTALE", "Stale file handle" },                         .{ 122, "EDQUOT", "Disk quota exceeded" },
    .{ 125, "ECANCELED", "Operation canceled" },                     .{ 129, "EKEYREJECTED", "Key was rejected by service" },
    .{ 130, "EOWNERDEAD", "Owner died" },                            .{ 131, "ENOTRECOVERABLE", "State not recoverable" },
    // The kernel's own, which a tracer sees when a signal interrupts a call.
    .{ 512, "ERESTARTSYS", "To be restarted if SA_RESTART is set" }, .{ 513, "ERESTARTNOINTR", "To be restarted" },
    .{ 514, "ERESTARTNOHAND", "To be restarted if no handler" },     .{ 516, "ERESTART_RESTARTBLOCK", "Interrupted by signal" },
};
