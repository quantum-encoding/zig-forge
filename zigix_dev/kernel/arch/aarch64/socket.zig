/// Socket abstraction layer — pool of sockets with VFS-integrated I/O.

const vfs = @import("vfs.zig");
const scheduler = @import("scheduler.zig");
const udp = @import("udp.zig");
const tcp = @import("tcp.zig");
const epoll = @import("epoll.zig");
const spinlock = @import("spinlock.zig");

pub const AF_INET: u16 = 2;
pub const SOCK_STREAM: u16 = 1;
pub const SOCK_DGRAM: u16 = 2;
pub const SOCK_RAW: u16 = 3;
pub const IPPROTO_ICMP: u16 = 1;
pub const IPPROTO_TCP: u16 = 6;
pub const IPPROTO_UDP: u16 = 17;

pub const S_IFSOCK: u32 = 0o140000;

const MAX_SOCKETS: usize = 512;
// --- UDP receive queues ---
//
// A UDP socket receives whole datagrams, each with the address it came from:
// recvfrom/recvmsg return exactly one, never a join of two, and tell the
// caller who sent it. Datagrams wait in a pool shared by all sockets; each
// socket queues indices into it. A datagram that finds its socket's queue or
// the pool full is dropped, which UDP allows. All of it is under socket_lock.

/// Largest payload kept: what fits one unfragmented Ethernet frame.
pub const UDP_DGRAM_MAX: usize = 1472;
const UDP_POOL_SIZE: usize = 64;
const UDP_QUEUE_LEN: usize = 8;

const UdpDatagram = struct {
    src_ip: u32 = 0,
    src_port: u16 = 0,
    len: u16 = 0,
    in_use: bool = false,
    data: [UDP_DGRAM_MAX]u8 = undefined,
};

var udp_pool: [UDP_POOL_SIZE]UdpDatagram = @splat(.{});

/// Queue `data` from src_ip:src_port on `sock`. False if it was dropped.
/// The caller holds socket_lock.
fn udpEnqueueLocked(sock: *Socket, src_ip: u32, src_port: u16, data: []const u8) bool {
    if (sock.udp_q_count >= UDP_QUEUE_LEN) return false;
    for (0..UDP_POOL_SIZE) |i| {
        const dg = &udp_pool[i];
        if (dg.in_use) continue;
        const len = @min(data.len, UDP_DGRAM_MAX);
        dg.in_use = true;
        dg.src_ip = src_ip;
        dg.src_port = src_port;
        dg.len = @intCast(len);
        for (0..len) |j| dg.data[j] = data[j];
        const tail = (@as(usize, sock.udp_q_head) + sock.udp_q_count) % UDP_QUEUE_LEN;
        sock.udp_q[tail] = @intCast(i);
        sock.udp_q_count += 1;
        return true;
    }
    return false;
}

/// Return every datagram queued on `sock` to the pool. Caller holds socket_lock.
fn udpFlushLocked(sock: *Socket) void {
    while (sock.udp_q_count > 0) {
        udp_pool[sock.udp_q[sock.udp_q_head]].in_use = false;
        sock.udp_q_head = @intCast((@as(usize, sock.udp_q_head) + 1) % UDP_QUEUE_LEN);
        sock.udp_q_count -= 1;
    }
}

pub const UdpReceived = struct {
    /// Bytes copied out.
    len: usize,
    /// Size of the datagram; larger than `len` if it was truncated.
    full_len: usize,
    src_ip: u32,
    src_port: u16,
};

/// Move the oldest datagram queued on `sock` into `out` (what does not fit is
/// discarded) and report its size and sender. Null if none is queued; then
/// `waiter_pid`, unless 0, is recorded as the process to wake when one comes.
pub fn udpReceive(sock: *Socket, out: []u8, waiter_pid: u64) ?UdpReceived {
    socket_lock.acquire();
    defer socket_lock.release();
    if (sock.udp_q_count == 0) {
        if (waiter_pid != 0) sock.blocked_pid = waiter_pid;
        return null;
    }
    const dg = &udp_pool[sock.udp_q[sock.udp_q_head]];
    const n: usize = @min(out.len, dg.len);
    for (0..n) |i| out[i] = dg.data[i];
    const got = UdpReceived{ .len = n, .full_len = dg.len, .src_ip = dg.src_ip, .src_port = dg.src_port };
    dg.in_use = false;
    sock.udp_q_head = @intCast((@as(usize, sock.udp_q_head) + 1) % UDP_QUEUE_LEN);
    sock.udp_q_count -= 1;
    return got;
}

/// Give a TCP socket bound to port 0 a local port from the dynamic range that
/// no connection and no other bound socket uses, so it can listen and
/// getsockname can report where. False if none is free.
pub fn tcpEnsurePort(sock: *Socket) bool {
    var tries: usize = 0;
    while (tries < 64) : (tries += 1) {
        // Picked before socket_lock is taken: tcp_lock is never held under it.
        const candidate = tcp.pickEphemeralPort() orelse return false;
        socket_lock.acquire();
        defer socket_lock.release();
        if (sock.bound_port != 0) return true;
        var taken = false;
        for (0..MAX_SOCKETS) |i| {
            if (sockets[i].in_use and sockets[i].sock_type == SOCK_STREAM and sockets[i].bound_port == candidate) {
                taken = true;
                break;
            }
        }
        if (!taken) {
            sock.bound_port = candidate;
            return true;
        }
    }
    return false;
}

var next_udp_port: u16 = 49152;

/// Give an unbound UDP socket a local port from the dynamic range, so replies
/// to what it sends can find it. A socket that already has a port keeps it.
pub fn udpEnsurePort(sock: *Socket) void {
    socket_lock.acquire();
    defer socket_lock.release();
    if (sock.bound_port != 0) return;
    var tries: usize = 0;
    while (tries < 16384) : (tries += 1) {
        const candidate = next_udp_port;
        next_udp_port = if (next_udp_port == 65535) 49152 else next_udp_port + 1;
        var taken = false;
        for (0..MAX_SOCKETS) |i| {
            if (sockets[i].in_use and sockets[i].sock_type == SOCK_DGRAM and sockets[i].bound_port == candidate) {
                taken = true;
                break;
            }
        }
        if (!taken) {
            sock.bound_port = candidate;
            return;
        }
    }
}

/// Hard capacity of every accept queue. The effective per-socket limit is
/// min(listen() backlog, ACCEPT_QUEUE_SIZE) — see Socket.backlog.
pub const ACCEPT_QUEUE_SIZE: usize = 128;

pub const Socket = struct {
    family: u16,
    sock_type: u16,
    protocol: u16,
    bound_port: u16,
    remote_ip: u32,
    remote_port: u16,
    /// A connect() is in progress: it sent its SYN and is waiting, or will
    /// find the outcome when its call is replayed.
    connecting: bool = false,
    tcp_conn_idx: usize, // Index into tcp.connections[]
    // Datagrams waiting to be received, oldest first: indices into udp_pool
    udp_q: [UDP_QUEUE_LEN]u8,
    udp_q_head: u8,
    udp_q_count: u8,
    // For raw ICMP sockets
    icmp_rx_buf: [256]u8,
    icmp_rx_len: u16,
    icmp_rx_ready: bool,
    icmp_src_ip: u32,
    blocked_pid: u64,
    // Server (listen/accept) state
    listening: bool,
    accept_queue: [ACCEPT_QUEUE_SIZE]usize, // completed TCP connection indices
    accept_head: u8,
    accept_count: u8,
    accept_waiting_pid: u64,
    // Effective accept-queue limit set by listen(); 0 (never listened) means
    // full ACCEPT_QUEUE_SIZE capacity.
    backlog: u8,
    in_use: bool,
    so_reuseaddr: bool,
    tcp_nodelay: bool,
    so_keepalive: bool,
};

var sockets: [MAX_SOCKETS]Socket = @splat(emptySocket());
var socket_inodes: [MAX_SOCKETS]vfs.Inode = undefined;
var inodes_initialized: bool = false;

/// SMP lock protecting all socket table state: sockets[], socket_inodes[], inodes_initialized.
/// Lock ordering: never hold socket_lock while acquiring tcp_lock (or vice versa).
var socket_lock: spinlock.IrqSpinlock = .{};

const socket_ops = vfs.FileOperations{
    .read = socketRead,
    .write = socketWrite,
    .close = socketClose,
    .readdir = null,
};

fn emptySocket() Socket {
    return .{
        .family = 0,
        .sock_type = 0,
        .protocol = 0,
        .bound_port = 0,
        .remote_ip = 0,
        .remote_port = 0,
        .tcp_conn_idx = 0,
        .udp_q = @splat(0),
        .udp_q_head = 0,
        .udp_q_count = 0,
        .icmp_rx_buf = @as([256]u8, @splat(0)),
        .icmp_rx_len = 0,
        .icmp_rx_ready = false,
        .icmp_src_ip = 0,
        .blocked_pid = 0,
        .listening = false,
        .accept_queue = @as([ACCEPT_QUEUE_SIZE]usize, @splat(0)),
        .accept_head = 0,
        .accept_count = 0,
        .accept_waiting_pid = 0,
        .backlog = 0,
        .in_use = false,
        .so_reuseaddr = false,
        .tcp_nodelay = false,
        .so_keepalive = false,
    };
}

fn initInodes() void {
    for (0..MAX_SOCKETS) |i| {
        socket_inodes[i] = .{
            .ino = 0x20000 + i,
            .mode = S_IFSOCK | 0o666,
            .size = 0,
            .nlink = 1,
            .ops = &socket_ops,
            .fs_data = null,
        };
    }
    inodes_initialized = true;

    // Register UDP delivery callback
    udp.socket_deliver = deliverUdp;
}

/// Allocate a socket. Returns socket index or null.
pub fn allocSocket(family: u16, sock_type: u16, protocol: u16) ?usize {
    if (!inodes_initialized) initInodes();

    socket_lock.acquire();

    var slot: ?usize = null;
    for (0..MAX_SOCKETS) |i| {
        if (!sockets[i].in_use) {
            sockets[i] = emptySocket();
            sockets[i].family = family;
            sockets[i].sock_type = sock_type;
            sockets[i].protocol = protocol;
            sockets[i].in_use = true;
            slot = i;
            break;
        }
    }

    socket_lock.release();

    const i = slot orelse return null;

    // For TCP sockets, allocate a TCP connection (outside socket_lock —
    // tcp.allocConnection acquires tcp_lock internally).
    if (sock_type == SOCK_STREAM) {
        if (tcp.allocConnection()) |conn_idx| {
            socket_lock.acquire();
            sockets[i].tcp_conn_idx = conn_idx;
            socket_lock.release();
        } else {
            socket_lock.acquire();
            sockets[i].in_use = false;
            socket_lock.release();
            return null;
        }
    }

    return i;
}

pub fn getSocket(idx: usize) ?*Socket {
    if (idx >= MAX_SOCKETS) return null;

    socket_lock.acquire();
    const in_use = sockets[idx].in_use;
    socket_lock.release();

    if (!in_use) return null;
    return &sockets[idx];
}

pub fn getSocketInode(idx: usize) *vfs.Inode {
    if (!inodes_initialized) initInodes();
    return &socket_inodes[idx];
}

fn getSocketIndex(inode: *vfs.Inode) ?usize {
    const addr = @intFromPtr(inode);
    const base = @intFromPtr(&socket_inodes[0]);
    if (addr < base) return null;
    const offset = addr - base;
    const idx = offset / @sizeOf(vfs.Inode);
    if (idx >= MAX_SOCKETS) return null;
    return idx;
}

/// Public version for syscall handlers to find socket index from inode.
pub fn getSocketIndexFromInode(inode: *vfs.Inode) ?usize {
    return getSocketIndex(inode);
}

// --- VFS operations ---

fn socketRead(desc: *vfs.FileDescription, buf: [*]u8, count: usize) isize {
    const idx = getSocketIndex(desc.inode) orelse return 0;

    // Read socket type and TCP conn index under lock, then release before
    // calling into TCP (which acquires its own tcp_lock).
    socket_lock.acquire();
    const sock = &sockets[idx];
    const sock_type = sock.sock_type;
    const protocol = sock.protocol;
    const tcp_conn_idx = sock.tcp_conn_idx;
    socket_lock.release();

    if (sock_type == SOCK_STREAM) {
        // TCP read — tcp.recvData acquires tcp_lock internally
        return tcp.recvData(tcp_conn_idx, buf[0..count]);
    } else if (sock_type == SOCK_DGRAM) {
        // UDP read: one datagram; what does not fit the buffer is discarded.
        const pid: u64 = if (scheduler.currentProcess()) |proc| proc.pid else 0;
        const got = udpReceive(sock, buf[0..count], pid) orelse return -@as(isize, 11); // EAGAIN
        return @intCast(got.len);
    } else if (sock_type == SOCK_RAW and protocol == IPPROTO_ICMP) {
        // Raw ICMP socket — lock around ICMP rx buffer access
        socket_lock.acquire();

        if (!sock.icmp_rx_ready) {
            if (scheduler.currentProcess()) |proc| {
                sock.blocked_pid = proc.pid;
            }
            socket_lock.release();
            return -@as(isize, 11); // EAGAIN
        }
        const to_copy: usize = if (count > sock.icmp_rx_len) @as(usize, sock.icmp_rx_len) else count;
        for (0..to_copy) |i| {
            buf[i] = sock.icmp_rx_buf[i];
        }
        sock.icmp_rx_ready = false;

        socket_lock.release();
        return @intCast(to_copy);
    }
    return 0;
}

fn socketWrite(desc: *vfs.FileDescription, buf: [*]const u8, count: usize) isize {
    const idx = getSocketIndex(desc.inode) orelse return 0;

    // A datagram socket needs a source port before it sends, for the replies.
    if (sockets[idx].sock_type == SOCK_DGRAM) udpEnsurePort(&sockets[idx]);

    // Snapshot socket state under lock, release before calling TCP/UDP
    socket_lock.acquire();
    const sock = &sockets[idx];
    const sock_type = sock.sock_type;
    const tcp_conn_idx = sock.tcp_conn_idx;
    const bound_port = sock.bound_port;
    const remote_ip = sock.remote_ip;
    const remote_port = sock.remote_port;
    socket_lock.release();

    if (sock_type == SOCK_STREAM) {
        // tcp.sendData acquires tcp_lock internally
        return tcp.sendData(tcp_conn_idx, buf[0..count]);
    } else if (sock_type == SOCK_DGRAM) {
        if (remote_ip == 0) return -@as(isize, 107); // ENOTCONN
        if (udp.send(bound_port, remote_ip, remote_port, buf[0..count])) {
            return @intCast(count);
        }
        return -@as(isize, 5); // EIO
    }
    return 0;
}

fn socketClose(desc: *vfs.FileDescription) void {
    const idx = getSocketIndex(desc.inode) orelse return;

    // Snapshot socket state and drain accept queue indices under lock
    socket_lock.acquire();
    const sock = &sockets[idx];
    const is_listening = sock.listening;
    const sock_type = sock.sock_type;
    const tcp_conn_idx = sock.tcp_conn_idx;

    // Collect queued connection indices to free outside the lock
    var queued_conns: [ACCEPT_QUEUE_SIZE]usize = undefined;
    var queued_count: u8 = 0;

    if (is_listening) {
        while (sock.accept_count > 0) {
            queued_conns[queued_count] = sock.accept_queue[sock.accept_head];
            queued_count += 1;
            sock.accept_head = @truncate((@as(usize, sock.accept_head) + 1) % ACCEPT_QUEUE_SIZE);
            sock.accept_count -= 1;
        }
    }

    udpFlushLocked(sock);
    sock.in_use = false;
    socket_lock.release();

    // Free TCP resources outside socket_lock (tcp functions acquire tcp_lock)
    if (is_listening) {
        for (0..queued_count) |j| {
            tcp.freeConnection(queued_conns[j]);
        }
    } else if (sock_type == SOCK_STREAM) {
        tcp.close(tcp_conn_idx);
    }
}

// --- UDP delivery callback ---

fn deliverUdp(dst_port: u16, src_ip: u32, src_port: u16, data: []const u8) void {
    if (dst_port == 0) return; // no socket is ever bound to port 0

    var wake_pid: u64 = 0;

    // Find a socket bound to dst_port — scan and buffer write under lock
    socket_lock.acquire();

    for (0..MAX_SOCKETS) |i| {
        if (sockets[i].in_use and sockets[i].sock_type == SOCK_DGRAM and sockets[i].bound_port == dst_port) {
            const sock = &sockets[i];
            if (!udpEnqueueLocked(sock, src_ip, src_port, data)) {
                socket_lock.release();
                return;
            }

            // Save PID to wake outside the lock
            if (sock.blocked_pid != 0) {
                wake_pid = sock.blocked_pid;
                sock.blocked_pid = 0;
            }

            socket_lock.release();

            // Wake blocked reader and notify epoll outside lock
            if (wake_pid != 0) {
                scheduler.wakeProcess(wake_pid);
            }
            epoll.wakeAllWaiters();
            return;
        }
    }

    socket_lock.release();
}

/// Internal: find listening socket without acquiring the lock (caller must hold socket_lock).
fn findListeningSocketLocked(port: u16) ?usize {
    for (0..MAX_SOCKETS) |i| {
        if (sockets[i].in_use and sockets[i].listening and sockets[i].bound_port == port) {
            return i;
        }
    }
    return null;
}

/// Find a listening socket bound to the given port.
pub fn findListeningSocket(port: u16) ?usize {
    socket_lock.acquire();
    defer socket_lock.release();

    return findListeningSocketLocked(port);
}

/// Queue a completed server-side connection for accept().
/// Called from tcp.zig when a syn_received connection receives its ACK.
/// Caller must NOT hold tcp_lock (this function only acquires socket_lock).
pub fn queueAcceptedConnection(local_port: u16, conn_idx: usize) void {
    var wake_pid: u64 = 0;

    socket_lock.acquire();

    const sock_idx = findListeningSocketLocked(local_port) orelse {
        socket_lock.release();
        return;
    };
    const sock = &sockets[sock_idx];

    // Honor the listen() backlog: min(backlog, ACCEPT_QUEUE_SIZE).
    const limit: usize = if (sock.backlog == 0)
        ACCEPT_QUEUE_SIZE
    else
        @min(@as(usize, sock.backlog), ACCEPT_QUEUE_SIZE);
    if (sock.accept_count >= limit) {
        socket_lock.release();
        // Queue full — free the connection immediately (acquires tcp_lock;
        // safe: socket_lock already released). An established conn that is
        // never queued for accept() would otherwise hold its slot forever
        // (the reaper never touches established conns). The peer gets a RST
        // on its next segment (no matching connection).
        tcp.freeConnection(conn_idx);
        return;
    }

    const tail = (@as(usize, sock.accept_head) + @as(usize, sock.accept_count)) % ACCEPT_QUEUE_SIZE;
    sock.accept_queue[tail] = conn_idx;
    sock.accept_count += 1;

    // Save PID to wake outside the lock
    if (sock.accept_waiting_pid != 0) {
        wake_pid = sock.accept_waiting_pid;
        sock.accept_waiting_pid = 0;
    }

    socket_lock.release();

    // Wake process blocked on accept() and notify epoll outside lock
    if (wake_pid != 0) {
        scheduler.wakeProcess(wake_pid);
    }
    epoll.wakeAllWaiters();
}

/// Allocate a socket wrapping a pre-existing TCP connection (for accept).
pub fn allocSocketWithConn(family: u16, sock_type: u16, protocol: u16, conn_idx: usize) ?usize {
    if (!inodes_initialized) initInodes();

    socket_lock.acquire();
    defer socket_lock.release();

    for (0..MAX_SOCKETS) |i| {
        if (!sockets[i].in_use) {
            sockets[i] = emptySocket();
            sockets[i].family = family;
            sockets[i].sock_type = sock_type;
            sockets[i].protocol = protocol;
            sockets[i].tcp_conn_idx = conn_idx;
            sockets[i].in_use = true;
            return i;
        }
    }
    return null;
}

/// Deliver an ICMP reply to a raw ICMP socket (called from icmp.zig).
pub fn deliverIcmpReply(src_ip: u32, data: []const u8) void {
    var wake_pid: u64 = 0;

    socket_lock.acquire();

    for (0..MAX_SOCKETS) |i| {
        if (sockets[i].in_use and sockets[i].sock_type == SOCK_RAW and sockets[i].protocol == IPPROTO_ICMP) {
            const sock = &sockets[i];
            const to_copy = if (data.len > 256) 256 else data.len;
            for (0..to_copy) |j| {
                sock.icmp_rx_buf[j] = data[j];
            }
            sock.icmp_rx_len = @truncate(to_copy);
            sock.icmp_rx_ready = true;
            sock.icmp_src_ip = src_ip;

            // Save PID to wake outside the lock
            if (sock.blocked_pid != 0) {
                wake_pid = sock.blocked_pid;
                sock.blocked_pid = 0;
            }

            socket_lock.release();

            // Wake blocked reader and notify epoll outside lock
            if (wake_pid != 0) {
                scheduler.wakeProcess(wake_pid);
            }
            epoll.wakeAllWaiters();
            return;
        }
    }

    socket_lock.release();
}

/// Check poll/epoll readiness for a socket inode.
/// Returns bitmask of EPOLLIN/EPOLLOUT/EPOLLHUP.
pub fn checkReadiness(inode: *vfs.Inode) u32 {
    const idx = getSocketIndex(inode) orelse return 0;

    // Snapshot socket state under lock
    socket_lock.acquire();
    const sock = &sockets[idx];
    if (!sock.in_use) {
        socket_lock.release();
        return 0;
    }

    const is_listening = sock.listening;
    const sock_type = sock.sock_type;
    const tcp_conn_idx = sock.tcp_conn_idx;
    const udp_rx_count = sock.udp_q_count;
    const icmp_rx_ready = sock.icmp_rx_ready;
    const accept_count = sock.accept_count;
    socket_lock.release();

    var events: u32 = 0;

    if (is_listening) {
        // Listening socket: readable when connections are queued
        if (accept_count > 0) events |= 0x001; // EPOLLIN
        return events;
    }

    if (sock_type == SOCK_STREAM) {
        // tcp.getConnection reads tcp state — no socket_lock needed
        if (tcp.getConnection(tcp_conn_idx)) |conn| {
            if (conn.rx_count > 0) events |= 0x001; // EPOLLIN (data available)
            if (conn.state == .close_wait or conn.state == .closed or conn.state == .time_wait) {
                events |= 0x001 | 0x010; // EPOLLIN (EOF) | EPOLLHUP
            }
            if (conn.state == .established and conn.tx_count < conn.tx_buf.len) events |= 0x004; // EPOLLOUT (can write if tx_buf has space)
        } else {
            events |= 0x008 | 0x010; // EPOLLERR | EPOLLHUP (no connection)
        }
    } else if (sock_type == SOCK_DGRAM) {
        if (udp_rx_count > 0) events |= 0x001; // EPOLLIN
        events |= 0x004; // EPOLLOUT (UDP is always writable)
    } else if (sock_type == SOCK_RAW) {
        if (icmp_rx_ready) events |= 0x001; // EPOLLIN
        events |= 0x004; // EPOLLOUT
    }

    return events;
}
