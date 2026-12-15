//! The serial console as a terminal: the line discipline (tty/ldisc.zig)
//! between COM1 (and the PS/2 keyboard) and the processes using fd 0-2, and
//! the terminal ioctls.
//!
//! Every caller holds the kernel lock (arch/x86_64/klock.zig): system calls
//! and the receive interrupt alike, so the line discipline needs no lock of
//! its own.

const std = @import("std");
const ldisc = @import("../tty/ldisc.zig");
const serial = @import("../arch/x86_64/serial.zig");
const idt = @import("../arch/x86_64/idt.zig");
const console_fb = @import("console.zig");
const scheduler = @import("../proc/scheduler.zig");
const process = @import("../proc/process.zig");
const signal = @import("../proc/signal.zig");
const syscall = @import("../proc/syscall.zig");
const errno = @import("../proc/errno.zig");
const vfs = @import("../fs/vfs.zig");
const fd_table = @import("../fs/fd_table.zig");
const klog = @import("../klog/klog.zig");

var console: ldisc.Ldisc = .{};

/// Foreground process group: receives ISIG signals and SIGWINCH.
pub var fg_pgid: u64 = 0;

/// Bytes received from COM1 (TIOCGICOUNT rx).
var rx_count: u32 = 0;

/// Processes waiting in a read; all are woken when input arrives.
const MAX_WAITERS = 16;
var waiters: [MAX_WAITERS]u64 = @splat(0);

const SIGWINCH: u6 = 28;

/// Bytes go to COM1 and to the framebuffer console.
const LineSink = struct {
    pub fn write(_: LineSink, bytes: []const u8) void {
        for (bytes) |b| serial.writeByte(b);
        console_fb.write(bytes.ptr, bytes.len);
    }
};

pub fn isConsole(desc: *const vfs.FileDescription) bool {
    return desc.inode.ops == &fd_table.serial_ops;
}

// ---- Input -----------------------------------------------------------------

/// A byte from the COM1 receive interrupt.
pub fn receiveFromLine(b: u8) void {
    rx_count +%= 1;
    // The kernel log's command channel (">help") sees what is typed in
    // canonical mode; it takes nothing away from the reader.
    if (console.termios.lflag & ldisc.ICANON != 0) _ = klog.feedCommandByte(b);
    receive(b);
}

/// A key from the PS/2 keyboard, already turned into a byte.
pub fn receiveFromKeyboard(b: u8) void {
    receive(b);
}

fn receive(b: u8) void {
    const sig = console.receive(b, idt.getTickCount(), LineSink{});
    if (console.readable() or console.termios.lflag & ldisc.ICANON == 0) {
        for (&waiters) |*w| {
            if (w.* != 0) scheduler.wakeProcess(w.*);
            w.* = 0;
        }
        @import("../proc/epoll.zig").wakeAllWaiters();
    }
    const signo: u6 = switch (sig) {
        .none => return,
        .interrupt => signal.SIGINT,
        .quit => signal.SIGQUIT,
        .suspend_ => signal.SIGTSTP,
    };
    signalGroup(signo);
}

fn signalGroup(sig: u6) void {
    if (fg_pgid == 0) return;
    for (0..process.MAX_PROCESSES) |i| {
        if (process.getProcess(i)) |p| {
            if (p.pgid == fg_pgid and p.state != .zombie) signal.postSignal(p, sig);
        }
    }
}

/// False if the list is full.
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

/// What a process writes to the console (from kernel memory).
pub fn write(buf: [*]const u8, count: usize) isize {
    console.output(buf[0..count], LineSink{});
    return @intCast(count);
}

// ---- Reading ---------------------------------------------------------------

fn fail(frame: *idt.InterruptFrame, e: i64) void {
    frame.rax = @bitCast(-e);
}

/// The signature of the read call being made, the same when it is replayed.
fn callSig(frame: *const idt.InterruptFrame) u64 {
    return frame.rip ^ (frame.rsp << 1) ^ (frame.rdi << 17) ^ (frame.rax << 48);
}

/// read(2) on the console into `buf_addr` (checked with validateUserBuffer
/// by the caller). Waits, replaying the call when woken, unless the
/// descriptor is non-blocking.
pub fn read(frame: *idt.InterruptFrame, proc: *process.Process, desc: *vfs.FileDescription, buf_addr: u64, len: usize) void {
    const now = idt.getTickCount();
    const sig = callSig(frame);
    // A replayed call keeps the tick it started waiting at, for VTIME. The
    // poll bookkeeping fields hold it: a process waits in one call at a time.
    const started = if (!proc.event_wait and proc.poll_sig == sig) proc.poll_deadline else now;

    var tmp: [512]u8 = undefined;
    const want = @min(len, tmp.len);
    switch (console.read(tmp[0..want], now, started)) {
        .bytes => |n| {
            proc.poll_sig = 0;
            if (n > 0 and !syscall.copyToUser(proc.page_table, buf_addr, tmp[0..n])) return fail(frame, errno.EFAULT);
            frame.rax = n;
        },
        .wait => |until| {
            if (desc.flags & vfs.O_NONBLOCK != 0) {
                proc.poll_sig = 0;
                return fail(frame, errno.EAGAIN);
            }
            // With no room on the list, look again every tick.
            const listed = addWaiter(proc.pid);
            proc.event_wait = false;
            proc.poll_sig = sig;
            proc.poll_deadline = started;
            proc.wake_tick = until orelse (if (listed) 0 else now + 1);
            proc.state = .blocked;
            frame.rip -= 2; // back onto the syscall instruction
            scheduler.blockAndSchedule(frame);
        },
    }
}

/// readv(2) on the console: one terminal read into the first non-empty buffer.
pub fn readv(frame: *idt.InterruptFrame, proc: *process.Process, desc: *vfs.FileDescription, iov_addr: u64, cnt: usize) void {
    for (0..cnt) |i| {
        const entry_addr = iov_addr +% i * 16;
        var entry: [16]u8 = undefined;
        if (!syscall.validateUserBuffer(entry_addr, 16) or
            syscall.copyFromUserRaw(proc.page_table, entry_addr, &entry, 16) != 16) return fail(frame, errno.EFAULT);
        const base = std.mem.readInt(u64, entry[0..8], .little);
        const iov_len = std.mem.readInt(u64, entry[8..16], .little);
        if (iov_len == 0) continue;
        const n: usize = if (iov_len > 1048576) 1048576 else @truncate(iov_len);
        if (!syscall.validateUserBuffer(base, n)) return fail(frame, errno.EFAULT);
        return read(frame, proc, desc, base, n);
    }
    frame.rax = 0;
}

/// The console's file read operation, for paths that cannot wait: what is
/// there now, or EAGAIN.
pub fn readNow(buf: [*]u8, count: usize) isize {
    const now = idt.getTickCount();
    return switch (console.read(buf[0..count], now, now)) {
        .bytes => |n| @intCast(n),
        .wait => -@as(isize, errno.EAGAIN),
    };
}

/// A read would not wait (POLLIN).
pub fn readable() bool {
    return console.readable();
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

fn copyOut(proc: *process.Process, addr: u64, bytes: []const u8) bool {
    return syscall.validateUserBuffer(addr, bytes.len) and syscall.copyToUser(proc.page_table, addr, bytes);
}

fn copyIn(proc: *process.Process, addr: u64, bytes: []u8) bool {
    return syscall.validateUserBuffer(addr, bytes.len) and
        syscall.copyFromUserRaw(proc.page_table, addr, bytes, bytes.len) == bytes.len;
}

fn putU32(proc: *process.Process, addr: u64, v: u32) i64 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    return if (copyOut(proc, addr, &b)) 0 else -errno.EFAULT;
}

/// TIOCSPGRP may name only a process group that exists, and, unless the
/// caller is root, one with a process of the caller's own user in it: the
/// foreground group receives the signals typed on the console. (Linux
/// requires a group in the caller's session; there are no sessions here.)
fn mayTakeForeground(proc: *process.Process, pg: u32) i64 {
    if (pg == 0) return -errno.ESRCH;
    if (pg > 0x7FFF_FFFF) return -errno.EINVAL;
    var found = false;
    for (0..process.MAX_PROCESSES) |i| {
        if (process.getProcess(i)) |p| {
            if (p.pgid != pg or p.state == .zombie) continue;
            found = true;
            if (proc.euid == 0 or p.uid == proc.uid) return 0;
        }
    }
    return if (found) -errno.EPERM else -errno.ESRCH;
}

/// A terminal ioctl on the console: 0 or a negative errno.
pub fn ioctl(proc: *process.Process, request: u64, arg: u64) i64 {
    switch (request) {
        TCGETS => {
            const t = console.termios;
            return if (copyOut(proc, arg, std.mem.asBytes(&t))) 0 else -errno.EFAULT;
        },
        TCSETS, TCSETSW, TCSETSF => {
            var t: ldisc.Termios = undefined;
            if (!copyIn(proc, arg, std.mem.asBytes(&t))) return -errno.EFAULT;
            // Output is sent as it is written: nothing to drain for TCSETSW.
            console.setTermios(t, request == TCSETSF);
            return 0;
        },
        TCSBRK => return 0, // tcdrain: output is never queued
        TCFLSH => {
            // TCIFLUSH, TCOFLUSH, TCIOFLUSH; output is never queued.
            if (arg > 2) return -errno.EINVAL;
            if (arg != 1) console.flushInput();
            return 0;
        },
        TIOCGPGRP => return putU32(proc, arg, @truncate(fg_pgid)),
        TIOCSPGRP => {
            var b: [4]u8 = undefined;
            if (!copyIn(proc, arg, &b)) return -errno.EFAULT;
            const pg = std.mem.readInt(u32, &b, .little);
            const rc = mayTakeForeground(proc, pg);
            if (rc == 0) fg_pgid = pg;
            return rc;
        },
        TIOCOUTQ => return putU32(proc, arg, 0),
        FIONREAD => return putU32(proc, arg, console.available()),
        TIOCSTI => {
            // Typing into the console as someone else: root only.
            if (proc.euid != 0) return -errno.EPERM;
            var c: [1]u8 = undefined;
            if (!copyIn(proc, arg, &c)) return -errno.EFAULT;
            receive(c[0]);
            return 0;
        },
        TIOCGWINSZ => {
            const ws = console.winsize;
            return if (copyOut(proc, arg, std.mem.asBytes(&ws))) 0 else -errno.EFAULT;
        },
        TIOCSWINSZ => {
            var ws: ldisc.WinSize = undefined;
            if (!copyIn(proc, arg, std.mem.asBytes(&ws))) return -errno.EFAULT;
            if (console.setWinSize(ws)) signalGroup(SIGWINCH);
            return 0;
        },
        TIOCGICOUNT => {
            // struct serial_icounter_struct: cts dsr rng dcd rx tx frame
            // overrun parity brk buf_overrun reserved[9], all int.
            var ic: [80]u8 = @splat(0);
            std.mem.writeInt(u32, ic[16..20], rx_count, .little);
            std.mem.writeInt(u32, ic[20..24], console.tx, .little);
            return if (copyOut(proc, arg, &ic)) 0 else -errno.EFAULT;
        },
        else => return -errno.ENOTTY,
    }
}
