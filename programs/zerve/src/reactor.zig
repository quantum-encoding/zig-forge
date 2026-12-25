// Reactor — readiness event loop.
//
// macOS/BSD: kqueue. Linux: epoll. Both sit behind the same interface
// (addRead / enableWrite / disableWrite / del / poll / decode).
//
// Design notes:
//  - Read interest is level-triggered and persistent: we get notified whenever
//    a registered fd is readable, and drain it to EAGAIN.
//  - Write interest is armed only when a socket write returned EAGAIN and gone
//    once it has fired, so an idle keep-alive connection never sits in the
//    writable set burning wakeups. kqueue does that itself (ONESHOT); epoll has
//    one registration per fd, so the server calls `disableWrite` when the write
//    side is done. While a write waits, neither backend watches for input:
//    what cannot be processed yet would otherwise wake the loop forever.
//  - `udata` carries a tagged pointer to the connection (or 0 for a listener),
//    so event dispatch is O(1) with no fd→object map.

const std = @import("std");
const c = std.c;
const linux = std.os.linux;
const is_linux = @import("builtin").os.tag == .linux;

pub const Reactor = if (is_linux) Epoll else Kqueue;
/// What `poll` fills in and `decode` reads.
pub const RawEvent = if (is_linux) linux.epoll_event else c.Kevent;

const Epoll = struct {
    fd: i32,

    pub const Event = struct {
        udata: usize,
        events: u32,

        /// Errors and hang-ups come back as readable, where read() reports them.
        pub fn isWrite(self: Event) bool {
            return self.events & linux.EPOLL.OUT != 0;
        }
    };

    pub fn init() !Epoll {
        const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return error.EpollFailed;
        return .{ .fd = @intCast(rc) };
    }

    pub fn deinit(self: *Epoll) void {
        _ = linux.close(self.fd);
    }

    fn control(self: *Epoll, op: u32, fd: i32, events: u32, udata: usize) !void {
        var ev: linux.epoll_event = .{ .events = events, .data = .{ .ptr = udata } };
        if (linux.errno(linux.epoll_ctl(self.fd, op, fd, &ev)) != .SUCCESS) return error.EpollFailed;
    }

    pub fn addRead(self: *Epoll, fd: i32, udata: usize) !void {
        try self.control(linux.EPOLL.CTL_ADD, fd, linux.EPOLL.IN, udata);
    }

    pub fn enableWrite(self: *Epoll, fd: i32, udata: usize) !void {
        try self.control(linux.EPOLL.CTL_MOD, fd, linux.EPOLL.OUT, udata);
    }

    pub fn disableWrite(self: *Epoll, fd: i32, udata: usize) !void {
        try self.control(linux.EPOLL.CTL_MOD, fd, linux.EPOLL.IN, udata);
    }

    pub fn del(self: *Epoll, fd: i32) void {
        self.control(linux.EPOLL.CTL_DEL, fd, 0, 0) catch {};
    }

    /// As `Kqueue.poll`.
    pub fn poll(self: *Epoll, out: []RawEvent, timeout_ms: i32) usize {
        const rc = linux.epoll_wait(self.fd, out.ptr, @intCast(out.len), timeout_ms);
        return if (linux.errno(rc) == .SUCCESS) rc else 0;
    }

    pub fn decode(ev: RawEvent) Event {
        return .{ .udata = ev.data.ptr, .events = ev.events };
    }
};

const KqueueEvent = struct {
    udata: usize,
    filter: i16,
    flags: u16,
    /// Bytes available (read) / writable (write), or error code on EV.ERROR.
    data: isize,

    pub fn isRead(self: KqueueEvent) bool {
        return self.filter == c.EVFILT.READ;
    }
    pub fn isWrite(self: KqueueEvent) bool {
        return self.filter == c.EVFILT.WRITE;
    }
    pub fn isEof(self: KqueueEvent) bool {
        return (self.flags & c.EV.EOF) != 0;
    }
    pub fn isError(self: KqueueEvent) bool {
        return (self.flags & EV_ERROR) != 0;
    }
};

// EV.ERROR isn't in the std EV struct for macOS; it's 0x4000.
const EV_ERROR: u16 = 0x4000;

const Kqueue = struct {
    kq: i32,

    pub fn init() !Kqueue {
        const kq = c.kqueue();
        if (kq < 0) return error.KqueueFailed;
        return .{ .kq = @intCast(kq) };
    }

    pub fn deinit(self: *Kqueue) void {
        _ = c.close(self.kq);
    }

    fn change(self: *Kqueue, ident: i32, filter: i16, flags: u16, udata: usize) !void {
        const ev = c.Kevent{
            .ident = @intCast(ident),
            .filter = filter,
            .flags = flags,
            .fflags = 0,
            .data = 0,
            .udata = udata,
        };
        var ev_arr: [1]c.Kevent = .{ev};
        // eventlist must be a valid pointer even with nevents=0 — reuse ev_arr.
        const r = c.kevent(self.kq, &ev_arr, 1, &ev_arr, 0, null);
        if (r < 0) return error.KeventFailed;
    }

    /// Register (or re-arm) a persistent read filter on `fd`.
    pub fn addRead(self: *Kqueue, fd: i32, udata: usize) !void {
        try self.change(fd, c.EVFILT.READ, c.EV.ADD | c.EV.ENABLE, udata);
    }

    /// Arm a one-shot write filter on `fd` (used only when a write blocked), and stop
    /// watching for input until `disableWrite`.
    pub fn enableWrite(self: *Kqueue, fd: i32, udata: usize) !void {
        try self.change(fd, c.EVFILT.READ, c.EV.DISABLE, udata);
        try self.change(fd, c.EVFILT.WRITE, c.EV.ADD | c.EV.ENABLE | c.EV.ONESHOT, udata);
    }

    /// The write filter is one-shot, so it is gone already.
    pub fn disableWrite(self: *Kqueue, fd: i32, udata: usize) !void {
        try self.change(fd, c.EVFILT.READ, c.EV.ENABLE, udata);
    }

    /// Drop a connection's filters. Deleting the read filter is enough — the
    /// write filter is one-shot and self-clears; closing the fd removes the
    /// rest from the kqueue automatically.
    pub fn del(self: *Kqueue, fd: i32) void {
        self.change(fd, c.EVFILT.READ, c.EV.DELETE, 0) catch {};
    }

    /// Wait for events. `timeout_ms < 0` blocks indefinitely. Returns the
    /// number of events written into `out`. EINTR is reported as 0 events.
    pub fn poll(self: *Kqueue, out: []c.Kevent, timeout_ms: i32) usize {
        var ts: c.timespec = undefined;
        const tsp: ?*const c.timespec = if (timeout_ms < 0) null else blk: {
            ts = .{
                .sec = @divTrunc(timeout_ms, 1000),
                .nsec = @as(@TypeOf(ts.nsec), @intCast(@mod(timeout_ms, 1000))) * 1_000_000,
            };
            break :blk &ts;
        };
        // changelist must be a valid pointer even with nchanges=0 — reuse out.
        const n = c.kevent(self.kq, out.ptr, 0, out.ptr, @intCast(out.len), tsp);
        if (n < 0) return 0; // EINTR or transient — caller loops again
        return @intCast(n);
    }

    /// Decode a raw kevent into the backend-agnostic Event shape.
    pub fn decode(kev: c.Kevent) KqueueEvent {
        return .{ .udata = kev.udata, .filter = kev.filter, .flags = kev.flags, .data = kev.data };
    }
};
