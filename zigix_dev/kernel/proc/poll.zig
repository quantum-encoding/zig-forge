/// poll, ppoll, select, pselect6 — real readiness and real timeouts.
///
/// Readiness comes from the per-descriptor checks epoll uses (pipes, sockets,
/// the serial console; everything else is always ready). A call that finds
/// nothing ready and is allowed to wait blocks the process and rewinds RIP
/// onto the syscall instruction. When the process is woken — by an event
/// through epoll.wakeAllWaiters, or by the next timer tick — the syscall runs
/// again from the top with the same registers. A replay starts with nothing
/// but those registers, so the deadline of the waiting call is kept in the
/// process, keyed by a signature of the call.
///
/// Signal masks (ppoll, pselect6) are ignored, and a signal does not
/// interrupt the wait with EINTR: the call resumes after the handler.

const idt = @import("../arch/x86_64/idt.zig");
const scheduler = @import("scheduler.zig");
const process = @import("process.zig");
const syscall = @import("syscall.zig");
const fd_table = @import("../fs/fd_table.zig");
const epoll = @import("epoll.zig");
const errno = @import("errno.zig");

const POLLNVAL: u16 = 0x020;

/// Most pollfd entries one call looks at.
const MAX_POLLFDS: usize = 256;
const POLLFD_SIZE: usize = 8; // { i32 fd; i16 events; i16 revents; }
const FD_SET_BYTES: usize = 128; // 1024 descriptors

/// How long a call may wait.
const Timeout = union(enum) {
    none, // return at once
    forever,
    ticks: u64, // 10 ms ticks, at least 1
};

fn fail(frame: *idt.InterruptFrame, e: i64) void {
    frame.rax = @bitCast(-e);
}

fn msToTimeout(ms: u64) Timeout {
    if (ms == 0) return .none;
    return .{ .ticks = (ms + 9) / 10 };
}

/// Read a {seconds, sub-second} pair from user memory. `sub_per_ms` is the
/// number of sub-second units in a millisecond (timespec: 1_000_000,
/// timeval: 1_000). A null pointer means wait forever.
fn readTimeout(page_table: u64, addr: u64, sub_per_ms: u64) ?Timeout {
    if (addr == 0) return .forever;
    var raw: [16]u8 = undefined;
    if (!syscall.validateUserBuffer(addr, 16)) return null;
    if (syscall.copyFromUserRaw(page_table, addr, &raw, 16) < 16) return null;
    var sec: u64 = 0;
    var sub: u64 = 0;
    for (0..8) |k| {
        sec |= @as(u64, raw[k]) << @intCast(k * 8);
        sub |= @as(u64, raw[8 + k]) << @intCast(k * 8);
    }
    // Clamp far-future timeouts instead of overflowing.
    const capped_sec: u64 = @min(sec, 1 << 40);
    const ms = capped_sec * 1000 + (sub + sub_per_ms - 1) / sub_per_ms;
    return msToTimeout(ms);
}

/// What the caller should do after a pass that found nothing ready.
const Wait = enum { timed_out, blocked };

/// Nothing is ready. Either report the timeout, or block the process so the
/// syscall replays when it is woken. On `.blocked` the caller returns without
/// touching the frame again: it may already belong to another process.
fn waitOrTimeOut(frame: *idt.InterruptFrame, current: *process.Process, timeout: Timeout) Wait {
    const now = idt.getTickCount();
    // The replay re-executes the same instruction with the same registers.
    const sig = frame.rip ^ (frame.rsp << 1) ^ (frame.rdi << 17) ^ (frame.rax << 48);

    if (current.event_wait and current.poll_sig == sig) {
        // A replay of a call that is already waiting.
        if (current.poll_deadline != 0 and now >= current.poll_deadline) {
            current.event_wait = false;
            return .timed_out;
        }
    } else {
        switch (timeout) {
            .none => {
                current.event_wait = false;
                return .timed_out;
            },
            .forever => current.poll_deadline = 0,
            .ticks => |t| current.poll_deadline = now + t,
        }
        current.event_wait = true;
        current.poll_sig = sig;
    }

    frame.rip -= 2; // back onto `syscall` / `int 0x80`
    current.state = .blocked;
    scheduler.blockAndSchedule(frame);
    return .blocked;
}

fn done(current: *process.Process) void {
    current.event_wait = false;
}

// --- poll / ppoll ---

fn pollCommon(frame: *idt.InterruptFrame, current: *process.Process, timeout: Timeout) void {
    const fds_addr = frame.rdi;
    const nfds: usize = @truncate(@min(frame.rsi, MAX_POLLFDS));

    var entries: [MAX_POLLFDS * POLLFD_SIZE]u8 = undefined;
    const bytes = nfds * POLLFD_SIZE;
    if (nfds > 0) {
        if (!syscall.validateUserBuffer(fds_addr, bytes) or
            syscall.copyFromUserRaw(current.page_table, fds_addr, entries[0..bytes], bytes) < bytes)
        {
            done(current);
            return fail(frame, errno.EFAULT);
        }
    }

    var ready: u64 = 0;
    for (0..nfds) |i| {
        const e = entries[i * POLLFD_SIZE ..][0..POLLFD_SIZE];
        const fd: i32 = @bitCast(@as(u32, e[0]) | (@as(u32, e[1]) << 8) | (@as(u32, e[2]) << 16) | (@as(u32, e[3]) << 24));
        const events: u16 = @as(u16, e[4]) | (@as(u16, e[5]) << 8);

        var revents: u16 = 0;
        if (fd >= 0) { // a negative fd is skipped, revents 0
            if (fd_table.fdGet(&current.fds, @intCast(fd)) == null) {
                revents = POLLNVAL;
            } else {
                // POLLIN..POLLHUP share their values with EPOLLIN..EPOLLHUP.
                revents = @truncate(epoll.checkFdReadiness(&current.fds, @intCast(fd), events));
            }
        }
        e[6] = @truncate(revents);
        e[7] = @truncate(revents >> 8);
        if (revents != 0) ready += 1;
    }

    if (ready == 0) {
        switch (waitOrTimeOut(frame, current, timeout)) {
            .blocked => return,
            .timed_out => {},
        }
    }
    done(current);

    // Every entry's revents is written, zero included.
    if (nfds > 0 and !syscall.copyToUser(current.page_table, fds_addr, entries[0..bytes])) {
        return fail(frame, errno.EFAULT);
    }
    frame.rax = ready;
}

/// poll(fds, nfds, timeout_ms) — nr 7
pub fn sysPoll(frame: *idt.InterruptFrame) void {
    const current = scheduler.currentProcess() orelse return fail(frame, errno.ESRCH);
    const ms: i32 = @bitCast(@as(u32, @truncate(frame.rdx)));
    const timeout: Timeout = if (ms < 0) .forever else msToTimeout(@intCast(ms));
    pollCommon(frame, current, timeout);
}

/// ppoll(fds, nfds, timespec, sigmask, sigsetsize) — nr 271
pub fn sysPpoll(frame: *idt.InterruptFrame) void {
    const current = scheduler.currentProcess() orelse return fail(frame, errno.ESRCH);
    const timeout = readTimeout(current.page_table, frame.rdx, 1_000_000) orelse return fail(frame, errno.EFAULT);
    pollCommon(frame, current, timeout);
}

// --- select / pselect6 ---

fn selectCommon(frame: *idt.InterruptFrame, current: *process.Process, timeout: Timeout) void {
    const nfds: usize = @truncate(frame.rdi);
    if (nfds > fd_table.MAX_FDS or nfds > FD_SET_BYTES * 8) {
        done(current);
        return fail(frame, errno.EINVAL);
    }

    // read, write, except — in argument order
    const addrs = [3]u64{ frame.rsi, frame.rdx, frame.r10 };
    const wanted = [3]u32{ epoll.EPOLLIN, epoll.EPOLLOUT, epoll.EPOLLPRI };
    var in_sets: [3][FD_SET_BYTES]u8 = @splat(@splat(0));
    var out_sets: [3][FD_SET_BYTES]u8 = @splat(@splat(0));
    const set_bytes = (nfds + 7) / 8;

    for (0..3) |s| {
        if (addrs[s] == 0 or set_bytes == 0) continue;
        if (!syscall.validateUserBuffer(addrs[s], set_bytes) or
            syscall.copyFromUserRaw(current.page_table, addrs[s], in_sets[s][0..set_bytes], set_bytes) < set_bytes)
        {
            done(current);
            return fail(frame, errno.EFAULT);
        }
    }

    var ready: u64 = 0;
    for (0..nfds) |fd| {
        const byte = fd / 8;
        const mask: u8 = @as(u8, 1) << @as(u3, @truncate(fd));
        for (0..3) |s| {
            if (in_sets[s][byte] & mask == 0) continue;
            if (fd_table.fdGet(&current.fds, fd) == null) {
                done(current);
                return fail(frame, errno.EBADF);
            }
            var got = epoll.checkFdReadiness(&current.fds, @intCast(fd), wanted[s]);
            // A hang-up or error makes a descriptor readable (read returns at once).
            if (s == 0 and got & (epoll.EPOLLHUP | epoll.EPOLLERR) != 0) got |= epoll.EPOLLIN;
            if (got & wanted[s] != 0) {
                out_sets[s][byte] |= mask;
                ready += 1;
            }
        }
    }

    if (ready == 0) {
        switch (waitOrTimeOut(frame, current, timeout)) {
            .blocked => return,
            .timed_out => {},
        }
    }
    done(current);

    for (0..3) |s| {
        if (addrs[s] == 0 or set_bytes == 0) continue;
        if (!syscall.copyToUser(current.page_table, addrs[s], out_sets[s][0..set_bytes])) {
            return fail(frame, errno.EFAULT);
        }
    }
    frame.rax = ready;
}

/// select(nfds, readfds, writefds, exceptfds, timeval) — nr 23
pub fn sysSelect(frame: *idt.InterruptFrame) void {
    const current = scheduler.currentProcess() orelse return fail(frame, errno.ESRCH);
    const timeout = readTimeout(current.page_table, frame.r8, 1_000) orelse return fail(frame, errno.EFAULT);
    selectCommon(frame, current, timeout);
}

/// pselect6(nfds, readfds, writefds, exceptfds, timespec, sigmask) — nr 270
pub fn sysPselect6(frame: *idt.InterruptFrame) void {
    const current = scheduler.currentProcess() orelse return fail(frame, errno.ESRCH);
    const timeout = readTimeout(current.page_table, frame.r8, 1_000_000) orelse return fail(frame, errno.EFAULT);
    selectCommon(frame, current, timeout);
}
