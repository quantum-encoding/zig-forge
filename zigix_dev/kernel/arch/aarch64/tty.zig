//! The serial console as a terminal: the line discipline (tty/ldisc.zig)
//! between the UART and the processes using fd 0-2, and the terminal ioctls.
//!
//! `lock` serializes the line discipline: the UART receive interrupt (and the
//! timer's receive poll) on one CPU, readers, writers and ioctls on others.
//! Echo is sent with the lock held (UART TX lock nests inside it); what
//! processes write is processed under the lock and sent after it.

const std = @import("std");
const ldisc = @import("ldisc");
const uart = @import("uart.zig");
const spinlock = @import("spinlock.zig");
const scheduler = @import("scheduler.zig");
const process = @import("process.zig");
const signal = @import("signal.zig");
const timer = @import("timer.zig");
const vfs = @import("vfs.zig");
const fd_table = @import("fd_table.zig");
const exception = @import("exception.zig");
const syscall = @import("syscall.zig");

var lock: spinlock.IrqSpinlock = .{};
var console: ldisc.Ldisc = .{};

/// Foreground process group: receives ISIG signals and SIGWINCH.
pub var fg_pgid: u32 = 0;

/// Bytes received from the UART (TIOCGICOUNT rx).
var rx_count: u32 = 0;

/// Processes waiting in a read; all are woken when input arrives.
const MAX_WAITERS = 16;
var waiters: [MAX_WAITERS]u64 = @splat(0);

const SIGWINCH: u6 = 28;

const EFAULT: i64 = -14;
const EAGAIN: i64 = -11;
const EINVAL: i64 = -22;
const ENOTTY: i64 = -25;
const EPERM: i64 = -1;

/// Echo goes straight to the UART.
const EchoSink = struct {
    pub fn write(_: EchoSink, bytes: []const u8) void {
        for (bytes) |b| uart.writeByte(b);
    }
};

/// Collects processed output, sent once the lock is released.
const BufSink = struct {
    bytes: [512]u8 = undefined,
    len: usize = 0,

    pub fn write(self: *BufSink, b: []const u8) void {
        @memcpy(self.bytes[self.len..][0..b.len], b);
        self.len += b.len;
    }
};

pub fn isConsole(desc: *const vfs.FileDescription) bool {
    return desc.inode.ops == &fd_table.serial_ops;
}

// ---- Input -----------------------------------------------------------------

/// Bytes from the UART receive interrupt.
pub fn receiveFromLine(bytes: []const u8) void {
    lock.acquire();
    rx_count +%= @truncate(bytes.len);
    lock.release();
    for (bytes) |b| receiveOne(b);
}

/// One byte into the line discipline, as typed; then wake readers and send
/// any signal it produced.
fn receiveOne(b: u8) void {
    var woken: [MAX_WAITERS]u64 = @splat(0);
    lock.acquire();
    const sig = console.receive(b, timer.getTicks(), EchoSink{});
    const woken_any = console.readable() or console.termios.lflag & ldisc.ICANON == 0;
    if (woken_any) {
        woken = waiters;
        waiters = @splat(0);
    }
    const pg = fg_pgid;
    lock.release();

    for (woken) |pid| {
        if (pid != 0) scheduler.wakeProcess(pid);
    }
    if (woken_any) @import("epoll.zig").wakeAllWaiters();
    const signo: u6 = switch (sig) {
        .none => return,
        .interrupt => signal.SIGINT,
        .quit => signal.SIGQUIT,
        .suspend_ => signal.SIGTSTP,
    };
    signalGroup(pg, signo);
}

fn signalGroup(pg: u32, sig: u6) void {
    if (pg == 0) return;
    for (0..process.MAX_PROCESSES) |i| {
        if (process.getProcess(i)) |p| {
            if (p.pgid == pg and p.state != .zombie) signal.postSignal(p, sig);
        }
    }
}

/// Caller holds `lock`. False if the list is full.
fn addWaiter(pid: u64) bool {
    for (&waiters) |*w| {
        if (w.* == pid) return true;
    }
    for (&waiters) |*w| {
        if (w.* == 0) {
            w.* = pid;
            return true;
        }
    }
    return false;
}

// ---- Output ----------------------------------------------------------------

/// What a process writes to the console.
pub fn write(buf: [*]const u8, count: usize) isize {
    var off: usize = 0;
    while (off < count) {
        const n = @min(count - off, 256);
        var in: [256]u8 = undefined;
        @memcpy(in[0..n], buf[off..][0..n]);
        var out = BufSink{};
        lock.acquire();
        console.output(in[0..n], &out);
        lock.release();
        for (out.bytes[0..out.len]) |b| uart.writeByte(b);
        off += n;
    }
    return @intCast(count);
}

// ---- Reading ---------------------------------------------------------------

/// The signature of the read call being made, the same when it is replayed.
fn callSig(frame: *const exception.TrapFrame) u64 {
    return frame.elr ^ (frame.x[0] << 1) ^ (frame.x[1] << 17) ^ (frame.x[8] << 48);
}

/// read(2) on the console into user memory the caller made writable. Waits
/// (replaying the call when woken) unless the descriptor is non-blocking.
pub fn read(frame: *exception.TrapFrame, proc: *process.Process, desc: *vfs.FileDescription, buf: [*]u8, len: usize) i64 {
    const now = timer.getTicks();
    const sig = callSig(frame);
    // A replayed call keeps the tick it started waiting at, for VTIME. The
    // poll bookkeeping fields hold it: a process waits in one call at a time.
    const started = if (!proc.event_wait and proc.poll_sig == sig) proc.poll_deadline else now;

    var tmp: [512]u8 = undefined;
    const want = @min(len, tmp.len);
    lock.acquire();
    const r = console.read(tmp[0..want], now, started);
    switch (r) {
        .bytes => |n| {
            lock.release();
            proc.poll_sig = 0;
            @memcpy(buf[0..n], tmp[0..n]);
            return @intCast(n);
        },
        .wait => |until| {
            if (desc.flags & vfs.O_NONBLOCK != 0) {
                lock.release();
                proc.poll_sig = 0;
                return EAGAIN;
            }
            // With no room on the list, look again every tick.
            const listed = addWaiter(proc.pid);
            proc.event_wait = false;
            proc.poll_sig = sig;
            proc.poll_deadline = started;
            proc.wake_tick = until orelse (if (listed) 0 else now + 1);
            proc.state = .blocked;
            lock.release();
            frame.elr -= 4;
            scheduler.blockAndSchedule(frame);
            return 0;
        },
    }
}

/// readv(2) on the console: one terminal read into the first non-empty buffer.
pub fn readv(frame: *exception.TrapFrame, proc: *process.Process, desc: *vfs.FileDescription, iov_addr: u64, cnt: usize) i64 {
    for (0..cnt) |i| {
        const entry_addr = iov_addr +% i * 16;
        if (!syscall.ensureUserPages(proc.page_table, entry_addr, 16)) return EFAULT;
        const entry: [*]const u8 = @ptrFromInt(entry_addr);
        const base = readU64(entry, 0);
        const iov_len = readU64(entry, 8);
        if (iov_len == 0) continue;
        const n: usize = if (iov_len > 1048576) 1048576 else @truncate(iov_len);
        if (!syscall.ensureUserWritable(proc.page_table, base, n)) return EFAULT;
        return read(frame, proc, desc, @ptrFromInt(base), n);
    }
    return 0;
}

/// The console's file read operation, for paths that cannot wait: what is
/// there now, or EAGAIN.
pub fn readNow(buf: [*]u8, count: usize) isize {
    var tmp: [512]u8 = undefined;
    const want = @min(count, tmp.len);
    const now = timer.getTicks();
    lock.acquire();
    const r = console.read(tmp[0..want], now, now);
    lock.release();
    switch (r) {
        .bytes => |n| {
            @memcpy(buf[0..n], tmp[0..n]);
            return @intCast(n);
        },
        .wait => return EAGAIN,
    }
}

/// poll/epoll readiness: POLLIN when a read would not wait; always POLLOUT.
pub fn readiness() u32 {
    const POLLIN: u32 = 0x001;
    const POLLOUT: u32 = 0x004;
    lock.acquire();
    const in = console.readable();
    lock.release();
    return POLLOUT | (if (in) POLLIN else 0);
}

// ---- ioctl -----------------------------------------------------------------

const TCGETS: u64 = 0x5401;
const TCSETS: u64 = 0x5402;
const TCSETSW: u64 = 0x5403;
const TCSETSF: u64 = 0x5404;
const TCSBRK: u64 = 0x5409;
const TCFLSH: u64 = 0x540B;
const TIOCGPGRP: u64 = 0x540F;
const TIOCSPGRP: u64 = 0x5410;
const TIOCOUTQ: u64 = 0x5411;
const TIOCSTI: u64 = 0x5412;
const TIOCGWINSZ: u64 = 0x5413;
const TIOCSWINSZ: u64 = 0x5414;
const FIONREAD: u64 = 0x541B;
const TIOCGICOUNT: u64 = 0x545D;

fn readU64(p: [*]const u8, off: usize) u64 {
    var v: u64 = 0;
    for (0..8) |i| v |= @as(u64, p[off + i]) << @intCast(i * 8);
    return v;
}

fn copyOut(proc: *process.Process, addr: u64, bytes: []const u8) bool {
    if (!syscall.ensureUserWritable(proc.page_table, addr, bytes.len)) return false;
    const dst: [*]u8 = @ptrFromInt(addr);
    @memcpy(dst[0..bytes.len], bytes);
    return true;
}

fn copyIn(proc: *process.Process, addr: u64, bytes: []u8) bool {
    if (!syscall.ensureUserPages(proc.page_table, addr, bytes.len)) return false;
    const src: [*]const u8 = @ptrFromInt(addr);
    @memcpy(bytes, src[0..bytes.len]);
    return true;
}

fn putU32(proc: *process.Process, addr: u64, v: u32) i64 {
    const b = [4]u8{ @truncate(v), @truncate(v >> 8), @truncate(v >> 16), @truncate(v >> 24) };
    return if (copyOut(proc, addr, &b)) 0 else EFAULT;
}

/// TIOCSPGRP may name only a process group that exists, and, unless the
/// caller is root, one with a process of the caller's own user in it: the
/// foreground group receives the signals typed on the console. (Linux
/// requires a group in the caller's session; there are no sessions here.)
fn mayTakeForeground(proc: *process.Process, pg: u32) i64 {
    const ESRCH: i64 = -3;
    if (pg == 0 or pg > 0x7FFF_FFFF) return if (pg == 0) ESRCH else EINVAL;
    var found = false;
    for (0..process.MAX_PROCESSES) |i| {
        if (process.getProcess(i)) |p| {
            if (p.pgid != pg or p.state == .zombie) continue;
            found = true;
            if (proc.euid == 0 or p.uid == proc.uid) return 0;
        }
    }
    return if (found) EPERM else ESRCH;
}

/// A terminal ioctl on the console.
pub fn ioctl(proc: *process.Process, request: u64, arg: u64) i64 {
    switch (request) {
        TCGETS => {
            lock.acquire();
            const t = console.termios;
            lock.release();
            return if (copyOut(proc, arg, std.mem.asBytes(&t))) 0 else EFAULT;
        },
        TCSETS, TCSETSW, TCSETSF => {
            var t: ldisc.Termios = undefined;
            if (!copyIn(proc, arg, std.mem.asBytes(&t))) return EFAULT;
            // Output is sent as it is written: nothing to drain for TCSETSW.
            lock.acquire();
            console.setTermios(t, request == TCSETSF);
            lock.release();
            return 0;
        },
        TCSBRK => return 0, // tcdrain: output is never queued
        TCFLSH => {
            // TCIFLUSH, TCOFLUSH, TCIOFLUSH; output is never queued.
            if (arg > 2) return EINVAL;
            if (arg != 1) {
                lock.acquire();
                console.flushInput();
                lock.release();
            }
            return 0;
        },
        TIOCGPGRP => return putU32(proc, arg, fg_pgid),
        TIOCSPGRP => {
            var b: [4]u8 = undefined;
            if (!copyIn(proc, arg, &b)) return EFAULT;
            const pg = @as(u32, b[0]) | (@as(u32, b[1]) << 8) | (@as(u32, b[2]) << 16) | (@as(u32, b[3]) << 24);
            const rc = mayTakeForeground(proc, pg);
            if (rc == 0) fg_pgid = pg;
            return rc;
        },
        TIOCOUTQ => return putU32(proc, arg, 0),
        FIONREAD => {
            lock.acquire();
            const n = console.available();
            lock.release();
            return putU32(proc, arg, n);
        },
        TIOCSTI => {
            // Typing into the console as someone else: root only.
            if (proc.euid != 0) return EPERM;
            var c: [1]u8 = undefined;
            if (!copyIn(proc, arg, &c)) return EFAULT;
            receiveOne(c[0]);
            return 0;
        },
        TIOCGWINSZ => {
            lock.acquire();
            const ws = console.winsize;
            lock.release();
            return if (copyOut(proc, arg, std.mem.asBytes(&ws))) 0 else EFAULT;
        },
        TIOCSWINSZ => {
            var ws: ldisc.WinSize = undefined;
            if (!copyIn(proc, arg, std.mem.asBytes(&ws))) return EFAULT;
            lock.acquire();
            const changed = console.setWinSize(ws);
            const pg = fg_pgid;
            lock.release();
            if (changed) signalGroup(pg, SIGWINCH);
            return 0;
        },
        TIOCGICOUNT => {
            // struct serial_icounter_struct: cts dsr rng dcd rx tx frame
            // overrun parity brk buf_overrun reserved[9], all int.
            var ic: [80]u8 = @splat(0);
            lock.acquire();
            const rx = rx_count;
            const tx = console.tx;
            lock.release();
            for (0..4) |i| {
                ic[16 + i] = @truncate(rx >> @intCast(i * 8));
                ic[20 + i] = @truncate(tx >> @intCast(i * 8));
            }
            return if (copyOut(proc, arg, &ic)) 0 else EFAULT;
        },
        else => return ENOTTY,
    }
}
