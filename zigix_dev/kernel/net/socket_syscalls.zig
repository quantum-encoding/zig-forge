/// Socket syscall handlers (41-50) — socket, connect, accept, sendto, recvfrom, bind, listen, shutdown.

const idt = @import("../arch/x86_64/idt.zig");
const serial = @import("../arch/x86_64/serial.zig");
const vmm = @import("../mm/vmm.zig");
const hhdm = @import("../mm/hhdm.zig");
const types = @import("../types.zig");
const errno = @import("../proc/errno.zig");
const process = @import("../proc/process.zig");
const scheduler = @import("../proc/scheduler.zig");
const syscall = @import("../proc/syscall.zig");
const vfs = @import("../fs/vfs.zig");
const fd_table = @import("../fs/fd_table.zig");
const socket = @import("socket.zig");
const tcp = @import("tcp.zig");
const udp = @import("udp.zig");
const icmp = @import("icmp.zig");
const ethernet = @import("ethernet.zig");
const ipv4 = @import("ipv4.zig");

/// socket(domain, type, protocol) — nr 41
pub fn sysSocket(frame: *idt.InterruptFrame) void {
    const domain: u16 = @truncate(frame.rdi);
    // The type argument carries SOCK_NONBLOCK and SOCK_CLOEXEC above the type.
    const type_arg: u32 = @truncate(frame.rsi);
    const sock_type: u16 = @truncate(type_arg & SOCK_TYPE_MASK);
    const protocol: u16 = @truncate(frame.rdx);

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };

    if (domain != socket.AF_INET) {
        frame.rax = @bitCast(@as(i64, -errno.EAFNOSUPPORT));
        return;
    }

    // Validate type
    if (sock_type != socket.SOCK_STREAM and sock_type != socket.SOCK_DGRAM and sock_type != socket.SOCK_RAW) {
        frame.rax = @bitCast(@as(i64, -errno.EINVAL));
        return;
    }

    const sock_idx = socket.allocSocket(domain, sock_type, protocol) orelse {
        frame.rax = @bitCast(@as(i64, -errno.ENFILE));
        return;
    };

    // Create a VFS FileDescription for this socket
    const desc = vfs.allocFileDescription() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ENFILE));
        return;
    };
    desc.inode = socket.getSocketInode(sock_idx);
    desc.flags = vfs.O_RDWR | (if (type_arg & SOCK_NONBLOCK != 0) vfs.O_NONBLOCK else 0);
    desc.offset = 0;

    const fd_num = fd_table.fdAlloc(&current.fds, desc) orelse {
        vfs.releaseFileDescription(desc);
        frame.rax = @bitCast(@as(i64, -errno.EMFILE));
        return;
    };
    current.fd_cloexec[fd_num] = type_arg & SOCK_CLOEXEC != 0;

    frame.rax = fd_num;
}

/// connect(sockfd, addr, addrlen) — nr 42
pub fn sysConnect(frame: *idt.InterruptFrame) void {
    const fd = frame.rdi;
    const addr_ptr = frame.rsi;
    const addrlen = frame.rdx;

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };

    const desc = fd_table.fdGet(&current.fds, fd) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    // Read sockaddr_in from user (16 bytes)
    if (addrlen < 16 or !syscall.validateUserBuffer(addr_ptr, 16)) {
        frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        return;
    }

    var sa_buf: [16]u8 = undefined;
    const copied = syscall.copyFromUserRaw(current.page_table, addr_ptr, &sa_buf, 16);
    if (copied < 16) {
        frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        return;
    }

    // Parse sockaddr_in: family(2) + port(2 BE) + addr(4 BE) + zero(8)
    const sa_family: u16 = @as(u16, sa_buf[0]) | (@as(u16, sa_buf[1]) << 8);
    if (sa_family != socket.AF_INET) {
        frame.rax = @bitCast(@as(i64, -errno.EAFNOSUPPORT));
        return;
    }

    const port = ethernet.getU16BE(sa_buf[2..4]);
    const ip = ethernet.getU32BE(sa_buf[4..8]);

    // Find the socket from the fd's inode
    const sock_idx = getSocketFromDesc(desc) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };
    const sock = socket.getSocket(sock_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    if (sock.sock_type == socket.SOCK_STREAM) {
        // TCP connect (blocking)
        const conn = tcp.getConnection(sock.tcp_conn_idx) orelse {
            frame.rax = @bitCast(@as(i64, -errno.ECONNREFUSED));
            return;
        };

        if (!sock.connecting) {
            // A socket that is connected does not connect again.
            if (conn.state == .established) {
                frame.rax = @bitCast(@as(i64, -errno.EISCONN));
                return;
            }
            if (!tcp.connect(sock.tcp_conn_idx, ip, port)) {
                frame.rax = @bitCast(@as(i64, -errno.ECONNREFUSED));
                return;
            }
            sock.connecting = true;
        }

        // The answer may be in already: over loopback the reply to the SYN
        // is handled before the send returns, and a replay of this call after
        // a wake finds it here too.
        conn.waiting_pid = current.pid;
        if (conn.state == .established) {
            conn.waiting_pid = 0;
            sock.connecting = false;
            sock.remote_ip = ip;
            sock.remote_port = port;
            frame.rax = 0;
            return;
        }
        if (conn.state != .syn_sent) {
            conn.waiting_pid = 0;
            sock.connecting = false;
            frame.rax = @bitCast(@as(i64, -errno.ECONNREFUSED));
            return;
        }

        // Block until the handshake completes or is refused, then replay.
        sleepOnSocket(frame, current, desc.inode, 0x001 | 0x004);
        return;
    } else if (sock.sock_type == socket.SOCK_DGRAM) {
        // UDP connect just sets destination
        sock.remote_ip = ip;
        sock.remote_port = port;
        frame.rax = 0;
    } else {
        // Raw socket — just store remote IP
        sock.remote_ip = ip;
        frame.rax = 0;
    }
}

/// accept(sockfd, addr, addrlen) — nr 43
pub fn sysAccept(frame: *idt.InterruptFrame) void {
    acceptWithFlags(frame, 0);
}

/// accept4(sockfd, addr, addrlen, flags) — nr 288
pub fn sysAccept4(frame: *idt.InterruptFrame) void {
    acceptWithFlags(frame, @truncate(frame.r10));
}

/// accept, giving the new socket SOCK_NONBLOCK if `flags` asks for it.
fn acceptWithFlags(frame: *idt.InterruptFrame, flags: u32) void {
    const fd = frame.rdi;
    const addr_ptr = frame.rsi;
    // addrlen_ptr = frame.rdx (ignored for MVP)

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };

    const desc = fd_table.fdGet(&current.fds, fd) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    const sock_idx = getSocketFromDesc(desc) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };
    const sock = socket.getSocket(sock_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    if (!sock.listening) {
        frame.rax = @bitCast(@as(i64, -errno.EINVAL));
        return;
    }

    // Check for queued connections
    if (sock.accept_count == 0) {
        if (nonBlocking(desc)) {
            frame.rax = @bitCast(@as(i64, -errno.EAGAIN));
            return;
        }
        // Block until a connection arrives
        sock.accept_waiting_pid = current.pid;
        sleepOnSocket(frame, current, desc.inode, 0x001);
        return;
    }

    // Dequeue completed connection
    const conn_idx = sock.accept_queue[sock.accept_head];
    sock.accept_head = @truncate((@as(usize, sock.accept_head) + 1) % socket.ACCEPT_QUEUE_SIZE);
    sock.accept_count -= 1;

    const conn = tcp.getConnection(conn_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.ECONNABORTED));
        return;
    };

    // Create new socket wrapping this connection
    const new_sock_idx = socket.allocSocketWithConn(socket.AF_INET, socket.SOCK_STREAM, 0, conn_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.ENFILE));
        return;
    };

    // Set remote address on the new socket
    const new_sock = socket.getSocket(new_sock_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.ENFILE));
        return;
    };
    new_sock.remote_ip = conn.remote_ip;
    new_sock.remote_port = conn.remote_port;
    new_sock.bound_port = conn.local_port;

    // Create VFS FileDescription + fd
    const new_desc = vfs.allocFileDescription() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ENFILE));
        return;
    };
    new_desc.inode = socket.getSocketInode(new_sock_idx);
    new_desc.flags = vfs.O_RDWR | (if (flags & SOCK_NONBLOCK != 0) vfs.O_NONBLOCK else 0);
    new_desc.offset = 0;

    const new_fd = fd_table.fdAlloc(&current.fds, new_desc) orelse {
        vfs.releaseFileDescription(new_desc);
        frame.rax = @bitCast(@as(i64, -errno.EMFILE));
        return;
    };
    current.fd_cloexec[new_fd] = flags & SOCK_CLOEXEC != 0;

    // Write peer address to user if requested
    if (addr_ptr != 0) {
        var sa_buf: [16]u8 = @splat(0);
        sa_buf[0] = @truncate(socket.AF_INET); // sa_family low byte
        sa_buf[1] = @truncate(socket.AF_INET >> 8);
        ethernet.putU16BE(sa_buf[2..4], conn.remote_port);
        ethernet.putU32BE(sa_buf[4..8], conn.remote_ip);
        _ = syscall.copyToUser(current.page_table, addr_ptr, &sa_buf);
    }

    frame.rax = new_fd;
}

/// sendto(sockfd, buf, len, flags, dest_addr, addrlen) — nr 44
pub fn sysSendto(frame: *idt.InterruptFrame) void {
    const fd = frame.rdi;
    const buf_addr = frame.rsi;
    const len = frame.rdx;
    // flags = frame.r10 (4th arg)
    const dest_addr = frame.r8;
    const dest_addrlen = frame.r9;

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };

    const desc = fd_table.fdGet(&current.fds, fd) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    if (!syscall.validateUserBuffer(buf_addr, len)) {
        frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        return;
    }

    const sock_idx = getSocketFromDesc(desc) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };
    const sock = socket.getSocket(sock_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    // Determine destination
    var dst_ip: u32 = sock.remote_ip;
    var dst_port: u16 = sock.remote_port;

    if (dest_addr != 0 and dest_addrlen >= 16) {
        var sa_buf: [16]u8 = undefined;
        const sa_copied = syscall.copyFromUserRaw(current.page_table, dest_addr, &sa_buf, 16);
        if (sa_copied >= 8) {
            dst_port = ethernet.getU16BE(sa_buf[2..4]);
            dst_ip = ethernet.getU32BE(sa_buf[4..8]);
        }
    }

    // Copy user data page-by-page
    const actual_len: usize = if (len > 1472) 1472 else @truncate(len);
    var send_buf: [1472]u8 = undefined;
    var total_copied: usize = 0;
    var addr = buf_addr;
    var remaining = actual_len;

    while (remaining > 0) {
        const page_offset: usize = @truncate(addr & 0xFFF);
        const chunk = @min(remaining, types.PAGE_SIZE - page_offset);

        if (vmm.translate(current.page_table, addr)) |phys| {
            const ptr: [*]const u8 = @ptrFromInt(hhdm.physToVirt(phys));
            for (0..chunk) |i| {
                send_buf[total_copied + i] = ptr[i];
            }
            total_copied += chunk;
        } else {
            break;
        }
        addr += chunk;
        remaining -= chunk;
    }

    if (sock.sock_type == socket.SOCK_DGRAM) {
        socket.udpEnsurePort(sock); // an unbound socket needs a source port for replies
        if (udp.send(sock.bound_port, dst_ip, dst_port, send_buf[0..total_copied])) {
            frame.rax = total_copied;
        } else {
            frame.rax = @bitCast(@as(i64, -errno.EIO));
        }
    } else if (sock.sock_type == socket.SOCK_STREAM) {
        const sent = tcp.sendData(sock.tcp_conn_idx, send_buf[0..total_copied]);
        if (sent >= 0) {
            frame.rax = @as(u64, @bitCast(@as(i64, sent)));
        } else {
            frame.rax = @bitCast(@as(i64, -errno.EIO));
        }
    } else if (sock.sock_type == socket.SOCK_RAW and sock.protocol == socket.IPPROTO_ICMP) {
        // Raw ICMP send — data is a full ICMP packet
        if (ipv4.send(ipv4.PROTO_ICMP, dst_ip, send_buf[0..total_copied])) {
            frame.rax = total_copied;
        } else {
            frame.rax = @bitCast(@as(i64, -errno.EIO));
        }
    } else {
        frame.rax = @bitCast(@as(i64, -errno.EINVAL));
    }
}

/// recvfrom(sockfd, buf, len, flags, src_addr, addrlen) — nr 45
pub fn sysRecvfrom(frame: *idt.InterruptFrame) void {
    const fd = frame.rdi;
    const buf_addr = frame.rsi;
    const len = frame.rdx;
    // flags = frame.r10 (4th arg)
    // src_addr = frame.r8, addrlen = frame.r9 (ignored for MVP)

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };

    const desc = fd_table.fdGet(&current.fds, fd) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    if (!syscall.validateUserBuffer(buf_addr, len)) {
        frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        return;
    }

    const sock_idx = getSocketFromDesc(desc) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };
    const sock = socket.getSocket(sock_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    // Read from socket
    var kernel_buf: [4096]u8 = undefined;
    const read_len: usize = if (len > 4096) 4096 else @truncate(len);

    var result: isize = 0;

    if (sock.sock_type == socket.SOCK_STREAM) {
        result = tcp.recvData(sock.tcp_conn_idx, kernel_buf[0..read_len]);
    } else if (sock.sock_type == socket.SOCK_DGRAM) {
        // One whole datagram, and who sent it.
        if (socket.udpFront(sock)) |dg| {
            const to_copy: usize = @min(read_len, dg.len);
            for (0..to_copy) |i| kernel_buf[i] = dg.data[i];
            putSockaddrIn(current.page_table, frame.r8, frame.r9, dg.src_ip, dg.src_port);
            socket.udpPopFront(sock);
            if (to_copy == 0) {
                frame.rax = 0; // an empty datagram is a result, not "nothing yet"
                return;
            }
            result = @intCast(to_copy);
        } else {
            sock.blocked_pid = current.pid;
            result = -11; // EAGAIN
        }
    } else if (sock.sock_type == socket.SOCK_RAW and sock.protocol == socket.IPPROTO_ICMP) {
        if (!sock.icmp_rx_ready) {
            sock.blocked_pid = current.pid;
            result = -11; // EAGAIN
        } else {
            const to_copy: usize = if (read_len > sock.icmp_rx_len) @as(usize, sock.icmp_rx_len) else read_len;
            for (0..to_copy) |i| {
                kernel_buf[i] = sock.icmp_rx_buf[i];
            }
            sock.icmp_rx_ready = false;
            result = @intCast(to_copy);
        }
    }

    if (result == -11 and ((frame.r10 & MSG_DONTWAIT) != 0 or nonBlocking(desc))) {
        frame.rax = @bitCast(@as(i64, -errno.EAGAIN));
        return;
    }

    if (result == -11) {
        // EAGAIN — block. Set waiting_pid so the wake callback can find us.
        if (sock.sock_type == socket.SOCK_STREAM) {
            if (tcp.getConnection(sock.tcp_conn_idx)) |conn| {
                conn.waiting_pid = current.pid;
            }
        }
        sleepOnSocket(frame, current, desc.inode, 0x001);
        return;
    }

    if (result < 0) {
        frame.rax = @bitCast(@as(i64, result));
        return;
    }

    // Copy to user
    const bytes: usize = @intCast(result);
    if (bytes > 0) {
        if (syscall.copyToUser(current.page_table, buf_addr, kernel_buf[0..bytes])) {
            frame.rax = bytes;
        } else {
            frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        }
    } else {
        frame.rax = 0;
    }
}

/// bind(sockfd, addr, addrlen) — nr 49
pub fn sysBind(frame: *idt.InterruptFrame) void {

    const fd = frame.rdi;
    const addr_ptr = frame.rsi;
    const addrlen = frame.rdx;

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };

    const desc = fd_table.fdGet(&current.fds, fd) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    if (addrlen < 16 or !syscall.validateUserBuffer(addr_ptr, 16)) {
        frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        return;
    }

    var sa_buf: [16]u8 = undefined;
    const copied = syscall.copyFromUserRaw(current.page_table, addr_ptr, &sa_buf, 16);
    if (copied < 8) {
        frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        return;
    }

    const port = ethernet.getU16BE(sa_buf[2..4]);

    const sock_idx = getSocketFromDesc(desc) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };
    const sock = socket.getSocket(sock_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    sock.bound_port = port;
    // Port 0 asks the kernel to choose. A datagram socket gets its port now,
    // so getsockname reports it and replies can be delivered.
    if (port == 0 and sock.sock_type == socket.SOCK_DGRAM) socket.udpEnsurePort(sock);
    if (port == 0 and sock.sock_type == socket.SOCK_STREAM and !socket.tcpEnsurePort(sock)) {
        frame.rax = @bitCast(@as(i64, -errno.EADDRINUSE));
        return;
    }

    frame.rax = 0;
}

/// listen(sockfd, backlog) — nr 50
pub fn sysListen(frame: *idt.InterruptFrame) void {

    const fd = frame.rdi;
    const backlog_raw: i64 = @bitCast(frame.rsi);

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };

    const desc = fd_table.fdGet(&current.fds, fd) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    const sock_idx = getSocketFromDesc(desc) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };
    const sock = socket.getSocket(sock_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    // Must be a bound TCP socket
    if (sock.sock_type != socket.SOCK_STREAM) {
        frame.rax = @bitCast(@as(i64, -errno.EOPNOTSUPP));
        return;
    }
    if (sock.bound_port == 0) {
        frame.rax = @bitCast(@as(i64, -errno.EINVAL));
        return;
    }

    // Free the pre-allocated TCP connection (listening sockets don't use one)
    tcp.freeConnection(sock.tcp_conn_idx);
    sock.tcp_conn_idx = tcp.MAX_TCP_CONNECTIONS; // sentinel

    // Honor the backlog argument, clamped to [1, ACCEPT_QUEUE_SIZE] (Linux
    // clamps to SOMAXCONN the same way; backlog <= 0 still permits one
    // pending connection).
    const clamped: i64 = @max(1, @min(backlog_raw, @as(i64, @intCast(socket.ACCEPT_QUEUE_SIZE))));
    sock.backlog = @intCast(clamped);

    sock.listening = true;

    frame.rax = 0;
}

/// shutdown(sockfd, how) — nr 48
pub fn sysShutdown(frame: *idt.InterruptFrame) void {
    const fd = frame.rdi;
    // SHUT_RD 0, SHUT_WR 1, SHUT_RDWR 2
    if (frame.rsi > 2) {
        frame.rax = @bitCast(@as(i64, -errno.EINVAL));
        return;
    }

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };

    const desc = fd_table.fdGet(&current.fds, fd) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    const sock_idx = getSocketFromDesc(desc) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };
    const sock = socket.getSocket(sock_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    if (sock.sock_type == socket.SOCK_STREAM) {
        tcp.close(sock.tcp_conn_idx);
    }

    frame.rax = 0;
}

/// sendmsg(sockfd, msghdr, flags) — nr 46
/// Walks the iovec array in msg_iov, coalesces into a single send buffer
/// (capped at 1472 like sendto), and routes through TCP/UDP. Ignores
/// msg_control (no SCM_RIGHTS / fd-passing yet).
///
/// Linux msghdr (LP64, 56 bytes):
///   0:  msg_name        (u64 ptr)
///   8:  msg_namelen     (u32) + 4 pad
///  16:  msg_iov         (u64 ptr)
///  24:  msg_iovlen      (u64)
///  32:  msg_control     (u64 ptr)
///  40:  msg_controllen  (u64)
///  48:  msg_flags       (u32) + 4 pad
pub fn sysSendmsg(frame: *idt.InterruptFrame) void {
    const fd = frame.rdi;
    const msg_addr = frame.rsi;
    // flags = frame.rdx — ignored (MSG_NOSIGNAL etc.)

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };
    const desc = fd_table.fdGet(&current.fds, fd) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    if (!syscall.validateUserBuffer(msg_addr, 56)) {
        frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        return;
    }

    var msg: [56]u8 = undefined;
    if (syscall.copyFromUserRaw(current.page_table, msg_addr, &msg, 56) != 56) {
        frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        return;
    }
    const iov_addr = readU64LE(msg[16..24]);
    const iovlen = readU64LE(msg[24..32]);
    if (iovlen == 0 or iovlen > 1024 or iov_addr == 0) {
        frame.rax = @bitCast(@as(i64, -errno.EINVAL));
        return;
    }

    const sock_idx = getSocketFromDesc(desc) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };
    const sock = socket.getSocket(sock_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    // Optional sockaddr_in via msg_name (DGRAM/RAW).
    var dst_ip: u32 = sock.remote_ip;
    var dst_port: u16 = sock.remote_port;
    const name_ptr = readU64LE(msg[0..8]);
    const namelen = @as(u32, @truncate(readU64LE(msg[8..16]) & 0xFFFF_FFFF));
    if (name_ptr != 0 and namelen >= 16) {
        var sa_buf: [16]u8 = undefined;
        if (syscall.copyFromUserRaw(current.page_table, name_ptr, &sa_buf, 16) >= 8) {
            dst_port = ethernet.getU16BE(sa_buf[2..4]);
            dst_ip = ethernet.getU32BE(sa_buf[4..8]);
        }
    }

    // Walk iovec, coalesce up to 1472 bytes (matches sendto cap).
    var send_buf: [1472]u8 = undefined;
    var written: usize = 0;
    var i: u64 = 0;
    const cnt: usize = @truncate(iovlen);
    while (i < cnt and written < send_buf.len) : (i += 1) {
        const iov_entry_addr = iov_addr + i * 16;
        var iov_entry: [16]u8 = undefined;
        if (syscall.copyFromUserRaw(current.page_table, iov_entry_addr, &iov_entry, 16) != 16) break;
        const base = readU64LE(iov_entry[0..8]);
        const blen = readU64LE(iov_entry[8..16]);
        if (blen == 0) continue;

        const room = send_buf.len - written;
        const want: usize = if (blen > room) room else @truncate(blen);
        const got = syscall.copyFromUserRaw(current.page_table, base, send_buf[written .. written + want], want);
        written += got;
        if (got < want) break;
    }

    if (written == 0) {
        frame.rax = 0;
        return;
    }

    if (sock.sock_type == socket.SOCK_STREAM) {
        const sent = tcp.sendData(sock.tcp_conn_idx, send_buf[0..written]);
        if (sent >= 0) {
            frame.rax = @as(u64, @bitCast(@as(i64, sent)));
        } else {
            frame.rax = @bitCast(@as(i64, -errno.EIO));
        }
    } else if (sock.sock_type == socket.SOCK_DGRAM) {
        socket.udpEnsurePort(sock); // an unbound socket needs a source port for replies
        if (udp.send(sock.bound_port, dst_ip, dst_port, send_buf[0..written])) {
            frame.rax = written;
        } else {
            frame.rax = @bitCast(@as(i64, -errno.EIO));
        }
    } else if (sock.sock_type == socket.SOCK_RAW and sock.protocol == socket.IPPROTO_ICMP) {
        if (ipv4.send(ipv4.PROTO_ICMP, dst_ip, send_buf[0..written])) {
            frame.rax = written;
        } else {
            frame.rax = @bitCast(@as(i64, -errno.EIO));
        }
    } else {
        frame.rax = @bitCast(@as(i64, -errno.EINVAL));
    }
}

/// sendmmsg(fd, msgvec, vlen, flags) — nr 307. One sendmsg per entry; each
/// entry's msg_len receives the bytes sent. Returns the number of messages
/// sent, or the first one's error if none was.
///
/// Datagram sockets only: a datagram send never blocks, so the frame this
/// loop borrows for each sendmsg is still this call's when it returns.
pub fn sysSendmmsg(frame: *idt.InterruptFrame) void {
    const msgvec = frame.rsi;
    const vlen: usize = @truncate(@min(frame.rdx, 64));
    const flags = frame.r10;

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };
    const desc = fd_table.fdGet(&current.fds, frame.rdi) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };
    const sock = getSocketFromInode(desc.inode) orelse {
        frame.rax = @bitCast(@as(i64, -errno.ENOTSOCK));
        return;
    };
    if (sock.sock_type != socket.SOCK_DGRAM) {
        frame.rax = @bitCast(@as(i64, -errno.EOPNOTSUPP));
        return;
    }

    const MMSGHDR_SIZE: u64 = 64; // struct msghdr (56) + u32 msg_len + padding
    const saved_rsi = frame.rsi;
    const saved_rdx = frame.rdx;
    var sent: u64 = 0;
    var first_err: u64 = 0;
    for (0..vlen) |i| {
        const entry = msgvec + i * MMSGHDR_SIZE;
        frame.rsi = entry;
        frame.rdx = flags;
        sysSendmsg(frame);
        const r: i64 = @bitCast(frame.rax);
        if (r < 0) {
            if (sent == 0) first_err = frame.rax;
            break;
        }
        var len_buf: [4]u8 = undefined;
        const len32: u32 = @truncate(frame.rax);
        for (0..4) |b| len_buf[b] = @truncate(len32 >> @intCast(b * 8));
        _ = syscall.copyToUser(current.page_table, entry + 56, &len_buf);
        sent += 1;
    }
    frame.rsi = saved_rsi;
    frame.rdx = saved_rdx;
    frame.rax = if (sent > 0 or vlen == 0) sent else first_err;
}

/// recvmsg(sockfd, msghdr, flags) — nr 47
/// Walks the iovec array, fills each buffer with bytes received from the
/// socket. Blocks on EAGAIN like recvfrom. msg_name is left untouched;
/// msg_controllen + msg_flags are zeroed so libc sees no ancillary data.
pub fn sysRecvmsg(frame: *idt.InterruptFrame) void {
    const fd = frame.rdi;
    const msg_addr = frame.rsi;
    // flags = frame.rdx — ignored

    const current = scheduler.currentProcess() orelse {
        frame.rax = @bitCast(@as(i64, -errno.ESRCH));
        return;
    };
    const desc = fd_table.fdGet(&current.fds, fd) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    if (!syscall.validateUserBuffer(msg_addr, 56)) {
        frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        return;
    }

    var msg: [56]u8 = undefined;
    if (syscall.copyFromUserRaw(current.page_table, msg_addr, &msg, 56) != 56) {
        frame.rax = @bitCast(@as(i64, -errno.EFAULT));
        return;
    }
    const iov_addr = readU64LE(msg[16..24]);
    const iovlen = readU64LE(msg[24..32]);
    if (iovlen == 0 or iovlen > 1024 or iov_addr == 0) {
        frame.rax = @bitCast(@as(i64, -errno.EINVAL));
        return;
    }

    const sock_idx = getSocketFromDesc(desc) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };
    const sock = socket.getSocket(sock_idx) orelse {
        frame.rax = @bitCast(@as(i64, -errno.EBADF));
        return;
    };

    // Compute total iovec capacity, capped at the kernel staging buffer.
    var kernel_buf: [4096]u8 = undefined;
    var capacity: usize = 0;
    var iov_entries: [1024][2]u64 = undefined;
    var nentries: usize = 0;
    {
        var ii: u64 = 0;
        const cnt: usize = @truncate(iovlen);
        while (ii < cnt and capacity < kernel_buf.len) : (ii += 1) {
            const iov_entry_addr = iov_addr + ii * 16;
            var iov_entry: [16]u8 = undefined;
            if (syscall.copyFromUserRaw(current.page_table, iov_entry_addr, &iov_entry, 16) != 16) break;
            const base = readU64LE(iov_entry[0..8]);
            const blen = readU64LE(iov_entry[8..16]);
            const room = kernel_buf.len - capacity;
            const take: usize = if (blen > room) room else @truncate(blen);
            iov_entries[nentries] = .{ base, take };
            nentries += 1;
            capacity += take;
        }
    }
    if (capacity == 0) {
        frame.rax = 0;
        return;
    }

    var result: isize = 0;
    var msg_flags_out: u32 = 0;
    if (sock.sock_type == socket.SOCK_STREAM) {
        result = tcp.recvData(sock.tcp_conn_idx, kernel_buf[0..capacity]);
    } else if (sock.sock_type == socket.SOCK_DGRAM) {
        // One whole datagram, and who sent it (msg_name, msg_namelen).
        if (socket.udpFront(sock)) |dg| {
            const to_copy: usize = @min(capacity, dg.len);
            for (0..to_copy) |k| kernel_buf[k] = dg.data[k];
            msg_flags_out = if (dg.len > capacity) MSG_TRUNC else 0;
            const name_addr = readU64LE(msg[0..8]);
            putSockaddrIn(current.page_table, name_addr, if (name_addr != 0) msg_addr + 8 else 0, dg.src_ip, dg.src_port);
            socket.udpPopFront(sock);
            result = @intCast(to_copy);
        } else {
            sock.blocked_pid = current.pid;
            result = -11;
        }
    } else if (sock.sock_type == socket.SOCK_RAW and sock.protocol == socket.IPPROTO_ICMP) {
        if (!sock.icmp_rx_ready) {
            sock.blocked_pid = current.pid;
            result = -11;
        } else {
            const to_copy: usize = if (capacity > sock.icmp_rx_len) @as(usize, sock.icmp_rx_len) else capacity;
            for (0..to_copy) |k| kernel_buf[k] = sock.icmp_rx_buf[k];
            sock.icmp_rx_ready = false;
            result = @intCast(to_copy);
        }
    } else {
        frame.rax = @bitCast(@as(i64, -errno.EINVAL));
        return;
    }

    if (result == -11 and ((frame.rdx & MSG_DONTWAIT) != 0 or nonBlocking(desc))) {
        frame.rax = @bitCast(@as(i64, -errno.EAGAIN));
        return;
    }

    if (result == -11) {
        if (sock.sock_type == socket.SOCK_STREAM) {
            if (tcp.getConnection(sock.tcp_conn_idx)) |conn| {
                conn.waiting_pid = current.pid;
            }
        }
        sleepOnSocket(frame, current, desc.inode, 0x001);
        return;
    }

    if (result < 0) {
        frame.rax = @bitCast(@as(i64, result));
        return;
    }

    // Scatter bytes back across the iovec array.
    const total: usize = @intCast(result);
    var copied: usize = 0;
    var j: usize = 0;
    while (j < nentries and copied < total) : (j += 1) {
        const base = iov_entries[j][0];
        const take = iov_entries[j][1];
        if (take == 0) continue;
        const remain = total - copied;
        const want: usize = if (take > remain) remain else take;
        if (!syscall.copyToUser(current.page_table, base, kernel_buf[copied .. copied + want])) break;
        copied += want;
    }

    // msg_controllen = 0 (no ancillary data) and msg_flags.
    var tail16: [16]u8 = @splat(0);
    for (0..4) |b| tail16[8 + b] = @truncate(msg_flags_out >> @intCast(b * 8));
    _ = syscall.copyToUser(current.page_table, msg_addr + 40, &tail16);

    frame.rax = copied;
}

// --- Helpers ---

const SOCK_TYPE_MASK: u32 = 0xF;
const SOCK_NONBLOCK: u32 = 0o4000;

/// Sleep until a socket has what the caller waits for (`want`: EPOLLIN
/// 0x001 for data, a queued connection or end-of-file; EPOLLOUT 0x004 for
/// an established connection), with the call set to run again on waking.
///
/// The caller looked, found nothing, and registered itself with the socket
/// as the process to wake. What it waits for may have arrived between that
/// look and the registration, when no waker knew whom to wake: so the
/// socket is looked at once more after the process is marked asleep. If it
/// is ready the process does not sleep, and the call simply runs again.
fn sleepOnSocket(frame: *idt.InterruptFrame, current: *process.Process, inode: *vfs.Inode, want: u32) void {
    frame.rip -= 2;
    current.state = .blocked_on_net;
    if (socket.checkReadiness(inode) & (want | 0x008 | 0x010) != 0) {
        current.state = .running;
        return;
    }
    scheduler.blockAndSchedule(frame);
}
const SOCK_CLOEXEC: u32 = 0o2000000;

/// True if a call on `desc` that finds nothing to do must return EAGAIN
/// instead of waiting.
fn nonBlocking(desc: *const vfs.FileDescription) bool {
    return desc.flags & vfs.O_NONBLOCK != 0;
}

const MSG_DONTWAIT: u64 = 0x40;
const MSG_TRUNC: u32 = 0x20;

/// Write a sockaddr_in for ip:port (host order) to user memory and, through
/// `len_addr` if it is given, its length.
fn putSockaddrIn(page_table: u64, addr: u64, len_addr: u64, ip: u32, port: u16) void {
    if (addr == 0) return;
    var sa: [16]u8 = @splat(0);
    sa[0] = 2; // AF_INET
    sa[2] = @truncate(port >> 8); // network byte order
    sa[3] = @truncate(port);
    sa[4] = @truncate(ip >> 24);
    sa[5] = @truncate(ip >> 16);
    sa[6] = @truncate(ip >> 8);
    sa[7] = @truncate(ip);
    if (!syscall.validateUserBuffer(addr, 16)) return;
    _ = syscall.copyToUser(page_table, addr, &sa);
    if (len_addr != 0 and syscall.validateUserBuffer(len_addr, 4)) {
        const len: [4]u8 = .{ 16, 0, 0, 0 };
        _ = syscall.copyToUser(page_table, len_addr, &len);
    }
}

fn readU64LE(buf: []const u8) u64 {
    return @as(u64, buf[0]) |
        (@as(u64, buf[1]) << 8) |
        (@as(u64, buf[2]) << 16) |
        (@as(u64, buf[3]) << 24) |
        (@as(u64, buf[4]) << 32) |
        (@as(u64, buf[5]) << 40) |
        (@as(u64, buf[6]) << 48) |
        (@as(u64, buf[7]) << 56);
}

fn getSocketFromDesc(desc: *vfs.FileDescription) ?usize {
    return socket.getSocketIndexFromInode(desc.inode);
}

/// Get a Socket pointer from an inode. Used by getsockname/getpeername.
pub fn getSocketFromInode(inode: *vfs.Inode) ?*socket.Socket {
    const idx = socket.getSocketIndexFromInode(inode) orelse return null;
    return socket.getSocket(idx);
}
